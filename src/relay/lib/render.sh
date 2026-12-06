#!/bin/sh
# Config renderer shared by install.sh and tests/run_relay_tests.sh.
#
#   relay_render_config TEMPLATE PORT PSK_FILE IPS_JSON ERROR_LOG
#
# TEMPLATE  path to config/config.template.json
# PORT      decimal listening port, already validated by the caller
# PSK_FILE  file holding the base64 PSK (exactly 32 bytes decoded); the value
#           is read by awk from the file so it never appears in argv
# IPS_JSON  comma-separated JSON string literals for the block rule,
#           e.g. "10.0.0.0/8","169.254.0.0/16","::1/128"
# ERROR_LOG path of the warning/error log file Xray opens at startup
relay_render_config() {
    rr_template=$1
    rr_port=$2
    rr_psk_file=$3
    rr_ips=$4
    rr_error_log=$5
    awk -v port="$rr_port" -v ips="$rr_ips" -v pskfile="$rr_psk_file" \
        -v errlog="$rr_error_log" '
        BEGIN { while ((getline line < pskfile) > 0) psk = psk line }
        {
            gsub(/@PORT@/, port)
            gsub(/@PSK@/, psk)
            gsub(/@BLOCK_IPS@/, ips)
            gsub(/@ERROR_LOG@/, errlog)
            print
        }
    ' "$rr_template"
}
