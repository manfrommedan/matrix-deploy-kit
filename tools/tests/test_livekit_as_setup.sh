#!/usr/bin/env bash
# Тесты порядка миграции native LiveKit AS registration.

_make_livekit_as_fixture() {
    local root="$1"
    mkdir -p "$root/playbook/inventory" "$root/data/synapse/config" "$root/bin"
    touch "$root/playbook/setup.yml"
    cat >"$root/vars.yml" <<YAML
matrix_domain: example.com
matrix_base_data_path: $root/data
livekit_server_enabled: true
matrix_livekit_jwt_service_enabled: true
matrix_synapse_experimental_features_custom:
  msc4512_enabled: true
  msc4502_enabled: true
matrix_synapse_matrix_rtc_transports:
  - type: livekit
    url: '{{ livekit_server_websocket_public_url }}'
    livekit_service_url: '{{ matrix_livekit_jwt_service_public_url }}'
matrix_synapse_app_service_config_files:
  - /data/lk-as.yaml
matrix_livekit_jwt_service_appservice_registration_as_token: test-as-token
matrix_livekit_jwt_service_appservice_registration_hs_token: test-hs-token
livekit_server_path_prefix: /livekit-server
YAML
    printf 'legacy registration\n' >"$root/data/synapse/config/lk-as.yaml"
}

_nginx_stub() {
    cat >"$1/bin/nginx" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    chmod +x "$1/bin/nginx"
}

test_livekit_as_setup_skip_install_preserves_active_legacy_registration() {
    command -v fakeroot >/dev/null || skip "fakeroot is required"
    local root rc
    root=$(mktemp -d)
    _make_livekit_as_fixture "$root"
    _nginx_stub "$root"
    set +e
    PATH="$root/bin:$PATH" fakeroot bash tools/livekit-as-setup.sh \
        --skip-install --playbook-dir "$root/playbook" --vars "$root/vars.yml" \
        --domain example.com -y >/dev/null 2>&1
    rc=$?
    set +e
    assert_eq "$rc" 0 "skip-install onboarding must succeed" || {
        rm -rf "$root"
        return 1
    }
    assert test -f "$root/data/synapse/config/lk-as.yaml" || {
        rm -rf "$root"
        return 1
    }
    rm -rf "$root"
}

test_livekit_as_setup_removes_legacy_registration_only_after_successful_install() {
    command -v fakeroot >/dev/null || skip "fakeroot is required"
    local root rc
    root=$(mktemp -d)
    _make_livekit_as_fixture "$root"
    _nginx_stub "$root"
    cat >"$root/bin/just" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == "install-all" ]]; then
    [[ -f "$LEGACY_FILE" ]] || exit 42
fi
SH
    chmod +x "$root/bin/just"
    set +e
    PATH="$root/bin:$PATH" LEGACY_FILE="$root/data/synapse/config/lk-as.yaml" \
        fakeroot bash tools/livekit-as-setup.sh \
        --skip-smoke --playbook-dir "$root/playbook" --vars "$root/vars.yml" \
        --domain example.com -y >/dev/null 2>&1
    rc=$?
    set +e
    assert_eq "$rc" 0 "install-all must see legacy registration and succeed" || {
        rm -rf "$root"
        return 1
    }
    assert test ! -f "$root/data/synapse/config/lk-as.yaml" || {
        rm -rf "$root"
        return 1
    }
    rm -rf "$root"
}
