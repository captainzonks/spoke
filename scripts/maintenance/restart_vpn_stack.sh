#!/usr/bin/env bash
# ==============================================================================
# SPOKE - VPN STACK RESTART
# ==============================================================================
# Description: Properly restart the gluetun tunnels and their dependent containers
# Author: Matt Barham (with Claude Code assistance)
# Created: 2025-12-04
# Modified: 2026-12-18
# Version: 3.0.0
# Host: Your Server
# ==============================================================================
# Type: Shell Script (Bash)
# Component: Spoke / maintenance (VPN stack)
# Purpose: Handle container dependencies correctly when restarting VPN tunnels
# Issue: Each client shares its tunnel's network namespace, so restart order
#        matters. The torrenting module has two tunnels:
#          gluetun-qbit  -> qbittorrent, qsticky
#          gluetun-slskd -> slskd
# ==============================================================================
# Usage:
#   ./restart_vpn_stack.sh                # Restart every tunnel and its clients
#   ./restart_vpn_stack.sh gluetun-qbit   # Restart only the qBittorrent tunnel
#   ./restart_vpn_stack.sh gluetun-slskd  # Restart only the slskd tunnel
# Note: restart keeps the tunnel's container ID, so the clients rejoin cleanly.
#       If a tunnel was recreated instead, recreate its clients (make recreate).
# ==============================================================================

set -euo pipefail
IFS=$'\n\t'

# === Colors ===
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# === Configuration ===
TUNNELS=("gluetun-qbit" "gluetun-slskd")
MAX_WAIT_ATTEMPTS=30
WAIT_INTERVAL=2

# === Functions ===
print_header() {
    printf "${BLUE}===================================================================${NC}\n"
    printf "${BLUE}%s${NC}\n" "$1"
    printf "${BLUE}===================================================================${NC}\n"
}

print_status() {
    printf "${GREEN}[OK]${NC} %s\n" "$1"
}

print_warning() {
    printf "${YELLOW}[!]${NC} %s\n" "$1"
}

print_error() {
    printf "${RED}[X]${NC} %s\n" "$1"
}

# inspect, not "docker ps | grep -q": grep -q can end the pipe early under pipefail.
container_exists() {
    docker inspect --format '{{.Name}}' "$1" >/dev/null 2>&1
}

container_running() {
    [[ "$(docker inspect --format '{{.State.Running}}' "$1" 2>/dev/null || true)" == "true" ]]
}

# Containers that share a tunnel's network namespace, in start order.
dependents_of() {
    case "$1" in
        gluetun-qbit)  printf '%s\n' "qbittorrent" "qsticky" ;;
        gluetun-slskd) printf '%s\n' "slskd" ;;
        *) return 1 ;;
    esac
}

stop_dependent_containers() {
    local tunnel="$1" container
    local -a dependents
    mapfile -t dependents < <(dependents_of "$tunnel")

    print_header "Stopping Containers Using ${tunnel}"

    for container in "${dependents[@]}"; do
        if container_running "$container"; then
            printf "  Stopping ${YELLOW}%s${NC}..." "$container"
            if docker stop "$container" >/dev/null 2>&1; then
                printf " ${GREEN}done${NC}\n"
            else
                printf " ${RED}failed${NC}\n"
            fi
        else
            printf "  ${YELLOW}%s${NC} not running, skipping\n" "$container"
        fi
    done
    printf "\n"
}

restart_tunnel() {
    local tunnel="$1"
    print_header "Restarting ${tunnel}"

    printf "  Restarting ${YELLOW}%s${NC}..." "$tunnel"
    if docker restart "$tunnel" >/dev/null 2>&1; then
        printf " ${GREEN}done${NC}\n\n"
    else
        print_error "Failed to restart ${tunnel}"
        exit 1
    fi
}

wait_for_tunnel_healthy() {
    local tunnel="$1" status i
    print_header "Waiting for ${tunnel} to be Healthy"

    for i in $(seq 1 "$MAX_WAIT_ATTEMPTS"); do
        status=$(docker inspect --format='{{.State.Health.Status}}' "$tunnel" 2>/dev/null || echo "starting")

        if [[ "$status" == "healthy" ]]; then
            print_status "${tunnel} is healthy (attempt $i/$MAX_WAIT_ATTEMPTS)"
            printf "\n"
            return 0
        fi

        printf "  Attempt %02d/%02d: ${YELLOW}%s${NC}\n" "$i" "$MAX_WAIT_ATTEMPTS" "$status"
        sleep "$WAIT_INTERVAL"
    done

    print_warning "${tunnel} did not become healthy within $((MAX_WAIT_ATTEMPTS * WAIT_INTERVAL)) seconds"
    print_warning "Continuing anyway - dependent containers may have issues"
    printf "\n"
    return 1
}

start_dependent_containers() {
    local tunnel="$1" container
    local -a dependents
    mapfile -t dependents < <(dependents_of "$tunnel")

    print_header "Starting Containers Using ${tunnel}"

    for container in "${dependents[@]}"; do
        printf "  Starting ${YELLOW}%s${NC}..." "$container"
        if docker start "$container" >/dev/null 2>&1; then
            printf " ${GREEN}done${NC}\n"
        else
            printf " ${RED}failed${NC}\n"
        fi
        sleep 2  # Brief pause between starts
    done
    printf "\n"
}

show_final_status() {
    print_header "Final Status"

    printf "\n"
    docker ps \
        --filter "name=^gluetun-qbit$" --filter "name=^gluetun-slskd$" \
        --filter "name=^qbittorrent$" --filter "name=^qsticky$" --filter "name=^slskd$" \
        --format "table {{.Names}}\t{{.Status}}\t{{.State}}"
    printf "\n"
}

verify_vpn_connectivity() {
    local tunnel port external_ip
    print_header "Verifying VPN Connectivity"

    for tunnel in "${TUNNELS[@]}"; do
        container_running "$tunnel" || continue
        port=$(docker exec "$tunnel" cat /tmp/gluetun/forwarded_port 2>/dev/null || true)
        if [[ "$port" =~ ^[0-9]+$ && "$port" -gt 0 ]]; then
            print_status "${tunnel}: forwarded port ${port}"
        else
            print_warning "${tunnel}: no forwarded port yet"
        fi
    done

    # Check if qbittorrent is running first
    if ! container_running "qbittorrent"; then
        print_warning "qbittorrent not running, skipping external IP test"
        printf "\n"
        return
    fi

    printf "  Checking external IP via qbittorrent..."
    external_ip=$(docker exec qbittorrent curl -s --max-time 10 https://api.ipify.org 2>/dev/null || echo "FAILED")

    if [[ "$external_ip" == "FAILED" ]]; then
        print_error "Failed to get external IP"
    elif [[ "$external_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        print_status "External IP: $external_ip"
    else
        print_warning "Unexpected response: $external_ip"
    fi
    printf "\n"
}

usage() {
    printf "Usage: %s [%s]\n" "$(basename "$0")" "$(IFS='|'; printf '%s' "${TUNNELS[*]}")" >&2
}

# === Main ===
main() {
    local -a selected=("${TUNNELS[@]}")
    local tunnel known

    if [[ $# -gt 1 ]]; then
        usage
        exit 2
    fi
    if [[ $# -eq 1 ]]; then
        known=false
        for tunnel in "${TUNNELS[@]}"; do
            [[ "$1" == "$tunnel" ]] && known=true
        done
        if [[ "$known" != true ]]; then
            print_error "Unknown tunnel: $1"
            usage
            exit 2
        fi
        selected=("$1")
    fi

    print_header "VPN Stack Restart"
    printf "\n"

    for tunnel in "${selected[@]}"; do
        if ! container_exists "$tunnel"; then
            print_error "Container not found: ${tunnel}"
            exit 1
        fi
    done

    for tunnel in "${selected[@]}"; do
        stop_dependent_containers "$tunnel"
        restart_tunnel "$tunnel"
        wait_for_tunnel_healthy "$tunnel" || true
        start_dependent_containers "$tunnel"
    done

    show_final_status
    verify_vpn_connectivity

    print_header "VPN Stack Restart Complete"
}

# Run main function
main "$@"
