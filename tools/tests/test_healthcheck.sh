#!/usr/bin/env bash
# Тесты для tools/healthcheck.sh.

setup() {
    HC_TMP=$(mktemp -d)
    mkdir -p "$HC_TMP/bin"

    cat >"$HC_TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    info) exit 0 ;;
    --version) echo "Docker version test" ;;
    inspect)
        target="${*: -1}"
        if [[ "$target" == "matrix-synapse" ]]; then
            [[ "${MOCK_SYNAPSE_STATE:-missing}" == "missing" ]] && exit 1
            echo "$MOCK_SYNAPSE_STATE"
            exit 0
        fi
        if [[ "$target" == "matrix-postgres" ]]; then
            echo true
            exit 0
        fi
        exit 1
        ;;
    exec) exit 0 ;;
    compose) exit 1 ;;
esac
EOF

    cat >"$HC_TMP/bin/ss" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF

    cat >"$HC_TMP/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

    chmod +x "$HC_TMP/bin/docker" "$HC_TMP/bin/ss" "$HC_TMP/bin/systemctl"
}

teardown() {
    rm -rf "$HC_TMP"
}

test_healthcheck_accepts_mdad_without_compose() {
    local out
    out=$(PATH="$HC_TMP/bin:$PATH" MOCK_SYNAPSE_STATE=true \
        bash tools/healthcheck.sh --no-backup 2>&1)
    assert_contains "$out" "✓ mdad" "MDAD deployment must be recognized" || return 1
    if [[ "$out" == *"docker-compose.yml не найден"* ]]; then
        fail "MDAD deployment must not produce a missing Compose warning"
        return 1
    fi
}

test_healthcheck_uses_mdad_backup_snapshot() {
    local out
    mkdir -p "$HC_TMP/mdad/last"
    printf 'dump' >"$HC_TMP/mdad/last/synapse-20261122-000000.sql.gz"
    out=$(PATH="$HC_TMP/bin:$PATH" MDAD_BACKUP_DIR="$HC_TMP/mdad" \
        bash tools/healthcheck.sh --backup-dir "$HC_TMP/missing" 2>&1)
    assert_contains "$out" "✓ backup свежесть" "fresh MDAD backup must be recognized" || return 1
    if [[ "$out" == *"backup dir"* ]]; then
        fail "existing MDAD backup must not produce a missing backup-dir warning"
        return 1
    fi
}
