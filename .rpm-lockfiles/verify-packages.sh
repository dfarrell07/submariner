#!/bin/bash
# Verify actual RPM package availability using dnf repoquery
#
# Runs dnf inside a container to check each package exists for each arch.
# This is the definitive test - same repos and tools as Konflux builds.
#
# Requires: podman, entitlement certs in /etc/pki/entitlement/
#
# Note: Cross-arch verification (e.g., checking aarch64 from x86_64) requires
# subscription entitlements that cover those architectures.

set -euo pipefail

DIR=$(cd "$(dirname "$0")" && pwd)

# Check prerequisites
command -v podman &>/dev/null || { echo "Requires: podman"; exit 1; }

# Get current cert ID
CERT_ID=$(ls /etc/pki/entitlement/*.pem 2>/dev/null | grep -v key | head -1 | xargs -r basename | sed 's/.pem//')
[[ -n "$CERT_ID" ]] || { echo "No entitlement certs in /etc/pki/entitlement/"; exit 1; }

# Copy certs to temp dir (avoids SELinux issues)
CERTS=$(mktemp -d)
trap 'rm -rf "$CERTS"' EXIT
mkdir -p "$CERTS/entitlement" "$CERTS/rhsm-ca"
cp /etc/pki/entitlement/* "$CERTS/entitlement/" 2>/dev/null || true
cp /etc/rhsm/ca/* "$CERTS/rhsm-ca/" 2>/dev/null || true

echo -e "\033[1mPackage Availability\033[0m"
echo

podman run --rm \
    -v "$DIR:/lf:ro" \
    -v "$CERTS/entitlement:/etc/pki/entitlement:ro,Z" \
    -v "$CERTS/rhsm-ca:/etc/rhsm/ca:ro,Z" \
    -e "CERT_ID=$CERT_ID" \
    registry.access.redhat.com/ubi9/ubi:latest bash -c '
        G="\033[32m" R="\033[31m" Y="\033[33m" B="\033[1m" N="\033[0m"

        # Disable subscription-manager plugin (avoids conflicts)
        mkdir -p /etc/dnf/plugins
        echo -e "[main]\nenabled=0" > /etc/dnf/plugins/subscription-manager.conf

        rm -f /etc/yum.repos.d/*.repo 2>/dev/null

        for comp in gateway route-agent globalnet; do
            echo -e "${B}$comp${N}"

            # Copy repos and fix cert IDs to match current host
            for repo in /lf/$comp/*.repo; do
                sed "s/[0-9]\{19\}/$CERT_ID/g" "$repo" > /etc/yum.repos.d/$(basename "$repo")
            done
            dnf clean all &>/dev/null

            pkgs=$(sed -n "/^packages:/,/^[a-z]/p" /lf/$comp/rpms.in.yaml | grep "^ *-" | sed "s/.*- //")
            arches=$(sed -n "/^arches:/,/^[a-z]/p" /lf/$comp/rpms.in.yaml | grep "^ *-" | sed "s/.*- //")
            pkg_list=$(echo $pkgs | tr "\n" " " | sed 's/ $//')
            pkg_count=$(echo $pkgs | wc -w)

            for arch in $arches; do
                printf "  %-8s " "$arch"

                # Query ALL packages at once (faster)
                found_pkgs=$(dnf -q repoquery --forcearch="$arch" $pkg_list 2>/dev/null |
                             sed "s/-[0-9].*$//" | sort -u)
                found=$(echo "$found_pkgs" | grep -c . || echo 0)

                if ((found == pkg_count)); then
                    echo -e "${G}$found OK${N}: $pkg_list"
                elif ((found == 0)); then
                    echo -e "${Y}no access${N}"
                else
                    # Find which packages are missing
                    ok="" missing=""
                    for pkg in $pkgs; do
                        if echo "$found_pkgs" | grep -q "^${pkg}$"; then
                            ok+=" $pkg"
                        else
                            missing+=" $pkg"
                        fi
                    done
                    echo -e "${R}$found/$pkg_count${N}"
                    echo -e "    ${G}found:${N}$ok"
                    echo -e "    ${R}missing:${N}$missing"
                fi
            done

            rm -f /etc/yum.repos.d/*.repo
            echo
        done
    '
