#!/usr/bin/env bats
# Code-review findings A3 (.vpnuri atomic write), A4 (QR PNG via awg_mktemp),
# B2 (expiry cleanup must drop .vpnuri.png; shared client-artifact helper).

load test_helper

@test "B2 _remove_client_files: removes all six artifacts incl .vpnuri.png" {
    local n=alice
    : > "$AWG_DIR/$n.conf"
    : > "$AWG_DIR/$n.png"
    : > "$AWG_DIR/$n.vpnuri"
    : > "$AWG_DIR/$n.vpnuri.png"
    : > "$KEYS_DIR/$n.private"
    : > "$KEYS_DIR/$n.public"

    run _remove_client_files "$n"
    [ "$status" -eq 0 ]
    for ext in conf png vpnuri vpnuri.png; do
        [ ! -e "$AWG_DIR/$n.$ext" ] || { echo "left behind: $n.$ext"; false; }
    done
    [ ! -e "$KEYS_DIR/$n.private" ]
    [ ! -e "$KEYS_DIR/$n.public" ]
}

@test "B2 _remove_client_files: defined in both awg_common scripts" {
    for f in awg_common.sh awg_common_en.sh; do
        run grep -E '^_remove_client_files\(\) \{' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -eq 0 ] || { echo "$f missing _remove_client_files"; false; }
        run grep -E '\$\{name\}\.vpnuri\.png' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -eq 0 ] || { echo "$f helper omits .vpnuri.png"; false; }
    done
}

@test "B2 expiry cleanup and manage remove both call _remove_client_files" {
    for f in awg_common.sh awg_common_en.sh; do
        run grep -E '_remove_client_files "\$name"' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -eq 0 ] || { echo "$f expiry cleanup not using helper"; false; }
    done
    # Since 6.5.0 manage remove reaches the helper through _expiry_cleanup_if_absent
    # (the same locked path as the cron job); the file set itself is checked end
    # to end in test_v650_rename.bats ("remove still deletes every file").
    for f in manage_amneziawg.sh manage_amneziawg_en.sh; do
        run grep -E '_expiry_cleanup_if_absent "\$_rname"' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -eq 0 ] || { echo "$f manage remove not using the locked cleanup"; false; }
    done
}

@test "A3 source: generate_vpn_uri writes .vpnuri via awg_mktemp + atomic mv" {
    for f in awg_common.sh awg_common_en.sh; do
        # No direct redirect into the final .vpnuri file anymore.
        run grep -E '"\$vpn_uri" > "\$uri_file"' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -ne 0 ] || { echo "$f still writes .vpnuri non-atomically"; false; }
        run grep -E 'mv -f "\$_uri_tmp" "\$uri_file"' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -eq 0 ] || { echo "$f missing atomic mv for .vpnuri"; false; }
    done
}

@test "A4 source: QR PNGs use awg_mktemp (no manual .tmp.\$\$)" {
    for f in awg_common.sh awg_common_en.sh; do
        run grep -F '${png_file}.tmp.$$' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -ne 0 ] || { echo "$f still uses manual .tmp.\$\$ for QR"; false; }
        # Both QR functions must obtain tmp_png from awg_mktemp_client (the
        # awg_mktemp flavour for client files that keeps a directory ACL, #437),
        # in the client's own folder since 6.6.0 (D#436: $AWG_DIR or clients/).
        run grep -cE 'tmp_png=\$\(awg_mktemp_client "\$_cdir"\)' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -eq 0 ]
        [ "$output" -ge 2 ] || { echo "$f: expected 2 awg_mktemp_client QR sites, got $output"; false; }
    done
}
