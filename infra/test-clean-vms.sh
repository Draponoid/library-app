#!/usr/bin/env bash
# Full host provisioning on two ephemeral Ubuntu guests inside the CI runner.
set -Eeuo pipefail
umask 077
: "${RUNNER_TEMP:?}"
report="$RUNNER_TEMP/lab7-clean-report"
mkdir -p "$report"
work=$(mktemp -d "$RUNNER_TEMP/lab7-clean-vms.XXXXXX")
exec > >(tee "$report/verification.log") 2>&1

cleanup() {
    local status=$? node pid
    if (( status != 0 )); then
        if declare -F guest >/dev/null; then
            printf '\n=== Application VM: routes, database reachability and container status ===\n'
            guest 2221 'ip -br -4 addr; ip -4 route; if timeout 8 bash -c "true >/dev/tcp/10.77.0.12/5543"; then echo "PostgreSQL port reachable"; else echo "PostgreSQL port unreachable"; fi; sudo docker compose -f /opt/library-lab7/staging/application/compose.yml config --quiet; sudo docker ps -a --format "{{.Names}} {{.Status}}"; sudo docker inspect --format "{{.Name}} {{json .State.Health}}" library-lab7-staging-app-app1-1 library-lab7-staging-app-app2-1 library-lab7-staging-app-nginx-1' || true
            printf '\n=== Database VM: routes, firewall and container status ===\n'
            guest 2222 'ip -br -4 addr; ip -4 route; sudo ufw status; sudo iptables -S LAB7_S_DB; sudo docker ps -a --format "{{.Names}} {{.Status}}"' || true
        fi
        for node in db app; do
            if [[ -s "$work/$node.console" ]]; then
                printf '\n=== %s guest console (last lines) ===\n' "$node"
                tail -n 40 "$work/$node.console"
            fi
        done
    fi
    for node in db app; do
        if [[ -s "$work/$node.pid" ]]; then
            read -r pid < "$work/$node.pid"
            kill -- "$pid" 2>/dev/null || true
        fi
    done
}
trap cleanup EXIT

image=ubuntu-24.04-minimal-cloudimg-amd64.img
digest=104057a8e744fa36b713544e6b8e73dc7af2ecbfd4fc24914b518b708906041d
printf '=== Download and verify Ubuntu Minimal 24.04 release 20261203 ===\n'
curl --fail --location --silent --show-error --retry 3 --max-time 180 \
    "https://cloud-images.ubuntu.com/minimal/releases/noble/release-20261203/$image" -o "$work/$image"
printf '%s  %s\n' "$digest" "$work/$image" | sha256sum --check

ssh-keygen -q -t ed25519 -N '' -f "$work/ssh"
cat > "$work/user-data" <<EOF
#cloud-config
users:
  - name: bootstrap
    shell: /bin/bash
    lock_passwd: true
    sudo: 'ALL=(ALL) NOPASSWD:ALL'
    ssh_authorized_keys:
      - $(cat "$work/ssh.pub")
ssh_pwauth: false
disable_root: true
EOF

accelerator=tcg,thread=multi
cpu=max
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    accelerator=kvm
    cpu=host
fi
printf '=== Boot two separate guests with QEMU (%s) ===\n' "$accelerator"

start_guest() {
    local node=$1 octet=$2 port=$3 peer=$4
    local uplink_mac="52:54:00:00:10:$octet" lan_mac="52:54:00:00:20:$octet"
    printf 'instance-id: lab7-%s\nlocal-hostname: lab7-%s\n' "$node" "$node" > "$work/$node.meta"
    cat > "$work/$node.network" <<EOF
version: 2
ethernets:
  uplink:
    match: {macaddress: '$uplink_mac'}
    dhcp4: true
  lab:
    match: {macaddress: '$lan_mac'}
    addresses: ['10.77.0.$octet/24']
EOF
    cloud-localds --network-config="$work/$node.network" "$work/$node.seed" "$work/user-data" "$work/$node.meta"
    qemu-img create -q -f qcow2 -F qcow2 -b "$work/$image" "$work/$node.qcow2" 12G
    cp /usr/share/OVMF/OVMF_VARS_4M.fd "$work/$node.efi"
    qemu-system-x86_64 -daemonize -pidfile "$work/$node.pid" -display none -monitor none \
        -serial "file:$work/$node.console" -machine q35 -accel "$accelerator" -cpu "$cpu" -smp 2 -m 2560 \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
        -drive "if=pflash,format=raw,file=$work/$node.efi" \
        -drive "if=virtio,format=qcow2,file=$work/$node.qcow2" \
        -drive "if=virtio,format=raw,readonly=on,file=$work/$node.seed" \
        -netdev "user,id=uplink,hostfwd=tcp:127.0.0.1:$port-:22" \
        -device "virtio-net-pci,netdev=uplink,mac=$uplink_mac" \
        -netdev "socket,id=lab,$peer" -device "virtio-net-pci,netdev=lab,mac=$lan_mac"
}
start_guest db 12 2222 listen=127.0.0.1:2277
start_guest app 11 2221 connect=127.0.0.1:2277

# Only the loopback forwards created above are enrolled. Subsequent SSH uses strict checking.
ssh_args=(-i "$work/ssh" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 -o "UserKnownHostsFile=$work/known_hosts")
guest() {
    local port=$1
    shift
    ssh "${ssh_args[@]}" -o StrictHostKeyChecking=yes -p "$port" bootstrap@127.0.0.1 "$@"
}
for port in 2221 2222; do
    deadline=$((SECONDS + 240))
    until ssh "${ssh_args[@]}" -o StrictHostKeyChecking=accept-new -p "$port" bootstrap@127.0.0.1 true 2>/dev/null; do
        if (( SECONDS >= deadline )); then
            printf 'Guest SSH on port %s did not become ready\n' "$port" >&2
            exit 1
        fi
        sleep 3
    done
    guest "$port" 'timeout 180 cloud-init status --wait'
    guest "$port" 'set -eu; hostname; . /etc/os-release; printf "OS: %s\n" "$PRETTY_NAME"; if command -v docker || id librarydeploy >/dev/null 2>&1; then echo "Expected a guest without Docker or librarydeploy" >&2; exit 1; fi; echo "Before Ansible: Docker and librarydeploy absent"'
done
admin_source=$(guest 2221 'printf "%s" "${SSH_CONNECTION%% *}"')
test "$admin_source" = "$(guest 2222 'printf "%s" "${SSH_CONNECTION%% *}"')"
[[ $admin_source =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]

export ANSIBLE_CONFIG="$PWD/infra/ansible.cfg" ANSIBLE_NOCOLOR=1 ANSIBLE_ANY_ERRORS_FATAL=true ANSIBLE_PIPELINING=true
openssl rand -hex 32 > "$work/vault.key"
cat > "$work/common.yml" <<EOF
ansible_user: bootstrap
ansible_ssh_private_key_file: $work/ssh
ansible_ssh_common_args: '-o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$work/known_hosts'
lab_admin_cidr: $admin_source/32
lab_client_cidr: 10.77.0.0/24
lab_app_image: ghcr.io/draponoid/library-app:sha-d979ac6931aacd0fc8e74815220fb05544790f87
lab_deploy_public_key: $(cat "$work/ssh.pub")
lab_manage_packages: true
lab_manage_ssh: true
lab_manage_firewall: true
lab_app_start_period: 90s
lab_app_wait_timeout: 240
EOF

cp -R infra/inventories/staging "$work/inventory"
for node in app db; do
    if [[ $node == app ]]; then octet=11; port=2221; else octet=12; port=2222; fi
    vars="$work/inventory/host_vars/lab_$node.yml"
    sed -i "s/^ansible_host:.*/ansible_host: 127.0.0.1/; s/^lab_bind_address:.*/lab_bind_address: 10.77.0.$octet/" "$vars"
    printf '\nansible_port: %s\n' "$port" >> "$vars"
done
cat <<EOF | ansible-vault encrypt --vault-password-file "$work/vault.key" --output "$work/staging.vault.yml" -
vault_db_password: "$(openssl rand -hex 24)"
vault_secret_key: "$(openssl rand -hex 32)"
vault_demo_librarian_password: "$(openssl rand -hex 12)"
vault_demo_reader_password: "$(openssl rand -hex 12)"
EOF
printf 'Staging Vault header: '
head -n 1 "$work/staging.vault.yml"

play() {
    ansible-playbook -i "$work/inventory/hosts.yml" infra/site.yml \
        -e "@$work/common.yml" -e "@$work/staging.vault.yml" --vault-password-file "$work/vault.key"
}

printf '\n=== First provisioning | packages, Docker, SSH and firewall enabled ===\n'
play | tee "$report/staging-first.log"
for port in 2221 2222; do
    guest "$port" 'set -eu; hostname; sudo docker compose version; sudo ufw status | grep "^Status: active"; test "$(id -Gn librarydeploy)" = librarydeploy; sudo sshd -T | grep -E "^permitrootlogin (without-password|prohibit-password|no)$"; sudo sshd -T | grep "^pubkeyauthentication yes$"'
done

printf '\n=== Repeat staging | expect changed=0 on both hosts ===\n'
play | tee "$report/staging-repeat.log"
python infra/check_idempotence.py "$report/staging-repeat.log"

printf '\n=== Repair a deliberate staging Nginx change ===\n'
nginx=/opt/library-lab7/staging/application/nginx.conf
compose='sudo docker compose -p library-lab7-staging-app -f /opt/library-lab7/staging/application/compose.yml'
before_config=$(guest 2221 "sudo sha256sum $nginx")
before_container=$(guest 2221 "$compose ps -q nginx")
guest 2221 "sudo sed -i 's/worker_connections 1024/worker_connections 256/' $nginx; sudo grep -F 'worker_connections 256' $nginx"
play | tee "$report/staging-repair.log"
after_container=$(guest 2221 "$compose ps -q nginx")
test "$before_config" = "$(guest 2221 "sudo sha256sum $nginx")"
[[ -n $before_container && -n $after_container && $before_container != "$after_container" ]]
guest 2221 "sudo grep -F 'worker_connections 1024' $nginx"
echo 'Nginx configuration restored and its container recreated.'

printf '\n=== Health from the other guest and secret file permissions ===\n'
health=$(guest 2222 'curl --fail --silent --show-error --max-time 10 http://10.77.0.11:8083/health')
printf '%s\n' "$health" | python -c 'import json, sys; data = json.load(sys.stdin); assert data["status"] == data["database"] == "ok"'
printf 'Staging HTTP 8083: %s\n' "$health"
guest 2222 'sudo docker volume inspect --format "{{.Name}}" library-lab7-staging-db_db-data'
for target in '2221 application' '2222 database'; do
    read -r port role <<< "$target"
    path="/opt/library-lab7/staging/$role/.env"
    test '600 root root' = "$(guest "$port" "sudo stat -c '%a %U %G' $path")"
    printf 'Staging %s .env: 600 root root\n' "$role"
done
echo 'Clean Ubuntu provisioning and verification passed on both VMs.'
