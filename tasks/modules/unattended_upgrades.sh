#!/bin/bash

#########################################
## DO NOT EXECUTE THIS SCRIPT DIRECTLY ##
#########################################

# Ensures unattended-upgrades is installed, configured, and scheduled.
# When the package is already present the config is always overwritten to
# guarantee all packages and kernels are covered (not just security updates).
# Runs every 3 hours (package lists refreshed at HH:00, upgrades applied at
# HH:30) so CVE patches reach the server quickly instead of waiting for a
# daily run.
# Dist-upgrade is intentionally excluded — run manually each month.
#
# Usage: unattended_upgrades_setup <return_var> [log_file]
#   return_var  Name of the caller's variable to set to "true" or "false"
#   log_file    Optional: path to append apt command output to
unattended_upgrades_setup() {
    local -n _result="${1}"
    local _log_file="${2:-}"

    clear

    local _pkg_installed=false
    # apt-daily.timer refreshes package lists, apt-daily-upgrade.timer applies
    # the upgrades. Both must run every 3 hours, otherwise upgrades would run
    # against stale package lists.
    local _update_timer_override_dir="/etc/systemd/system/apt-daily.timer.d"
    local _update_timer_override_file="$_update_timer_override_dir/override.conf"
    local _timer_override_dir="/etc/systemd/system/apt-daily-upgrade.timer.d"
    local _timer_override_file="$_timer_override_dir/override.conf"
    local _unattended_conf="/etc/apt/apt.conf.d/50unattended-upgrades"
    local _auto_upgrades_conf="/etc/apt/apt.conf.d/20auto-upgrades"

    dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null \
        | grep -q "ok installed" && _pkg_installed=true

    # Package not present — ask before installing
    if ! $_pkg_installed; then
        local description_text_array=(
            "$(center_heading_text "Unattended Upgrades")\n\n"
            "unattended-upgrades is NOT installed on this system.\n\n"
            "Installing it will allow the server to automatically apply all\n"
            "available package and kernel updates every 3 hours.\n\n"
            "Would you like to install and enable unattended-upgrades?\n\n"
            "1) yes\n"
            "2) no\n"
            "3) no (skip step)\n\n"
        )

        print_message_array "${main_banner_text_array[@]}"
        print_message_array "${task_description_text_array[@]}"
        print_message_array "${description_text_array[@]}"

        read -p "Possible answers (1/2/3): " _uu_answer
        printf "\n"
        clear_lines 1

        shopt -u nocasematch
        case $_uu_answer in
        1)
            clear
            printf "%s\n\n" "$(center_heading_text "Installing unattended-upgrades")"
            [ -n "$_log_file" ] && log_answer "installing unattended-upgrades" "yes"

            if [ -n "$_log_file" ]; then
                sudo apt-get install -y unattended-upgrades | tee -a "$_log_file"
            else
                sudo apt-get install -y unattended-upgrades
            fi
            ;;
        2)
            clear_lines 1
            _result="false"
            [ -n "$_log_file" ] && log_answer "unattended-upgrades setup" "no"
            return
            ;;
        3)
            clear_lines 1
            _result="true"
            [ -n "$_log_file" ] && log_answer "unattended-upgrades setup" "skipped"
            return
            ;;
        *) echo "Invalid answer, please enter (1/2/3)" ; return ;;
        esac
    else
        local description_text_array=(
            "$(center_heading_text "Unattended Upgrades")\n\n"
            "unattended-upgrades is installed on this system.\n\n"
            "It allows the server to automatically apply all\n"
            "available package and kernel updates every 3 hours.\n\n"
        )

        print_message_array "${main_banner_text_array[@]}"
        print_message_array "${task_description_text_array[@]}"
        print_message_array "${description_text_array[@]}"

        echo "unattended-upgrades already installed and enabled."
    fi

    wait_for_input "Press any key when you are ready to automatically configure unattended-upgrades..."

    # Package is present (just installed or was already there) — apply config
    printf "\n%s\n\n" \
        "$(center_heading_text "Configuring: all packages + kernels, every 3 hours")"
    [ -n "$_log_file" ] \
        && log_answer "configuring unattended-upgrades" "all packages + kernels every 3 hours"

    # Prompt user for each option. Format: "key|default|description"
    # Default true  → [Y/n], default false → [y/N]. Enter accepts the default.
    local _uu_opts=(
        "Unattended-Upgrade::AutoFixInterruptedDpkg|true|Auto-fix interrupted dpkg installs"
        "Unattended-Upgrade::MinimalSteps|true|Use minimal steps (allows safe interruption)"
        "Unattended-Upgrade::Remove-Unused-Kernel-Packages|true|Remove unused kernel packages after upgrade"
        "Unattended-Upgrade::Remove-New-Unused-Dependencies|true|Remove newly unused dependencies after upgrade"
        "Unattended-Upgrade::Automatic-Reboot|false|Automatically reboot after kernel updates"
    )

    printf "%s\n\n" "$(center_heading_text "Configure unattended-upgrades options")"

    for _uu_opt_val in "${_uu_opts[@]}"; do
        local _uu_opt="${_uu_opt_val%%|*}"
        local _uu_rest="${_uu_opt_val#*|}"
        local _uu_default="${_uu_rest%%|*}"
        local _uu_desc="${_uu_rest##*|}"

        if [ "$_uu_default" = "true" ]; then
            local _uu_hint="[Y/n]"
        else
            local _uu_hint="[y/N]"
        fi

        read -p "${_uu_desc} ${_uu_hint}: " _uu_input
        _uu_input="${_uu_input,,}"  # to lowercase

        if [ -z "$_uu_input" ]; then
            local _uu_val="$_uu_default"
        elif [ "$_uu_input" = "y" ]; then
            local _uu_val="true"
        else
            local _uu_val="false"
        fi

        [ -n "$_log_file" ] && log_answer "$_uu_opt" "$_uu_val"

        # Edit 50unattended-upgrades in-place: uncomment and set the option.
        # The sed pattern matches the assignment line regardless of comment state.
        if sudo grep -qE "(//[[:space:]]*)?${_uu_opt}" "$_unattended_conf"; then
            sudo sed -i -E \
                "s|^[[:space:]]*(//[[:space:]]*)?${_uu_opt}[[:space:]]*\"[^\"]*\";?|${_uu_opt} \"${_uu_val}\";|" \
                "$_unattended_conf"
        else
            printf '%s "%s";\n' "$_uu_opt" "$_uu_val" \
                | sudo tee -a "$_unattended_conf" > /dev/null
        fi
    done

    # Add Origins-Pattern block if not already present.
    # When defined, it takes precedence over Allowed-Origins and covers all
    # APT-trusted repos including third-party ones (Netdata, Netbird, etc.).
    if ! sudo grep -q "Unattended-Upgrade::Origins-Pattern" "$_unattended_conf"; then
        cat << 'ORIGINS' | sudo tee -a "$_unattended_conf" > /dev/null

// Added by gws-maintenance: upgrade all GPG-trusted repos
Unattended-Upgrade::Origins-Pattern {
    "origin=*";
};
ORIGINS
    fi

    # Enable periodic upgrades.
    # "always" disables apt's own day-based stamp check so that every timer
    # run does the work; the schedule is controlled by the systemd timers below.
    # (A value like "3h" is unreliable: the stamp check compares against
    # midnight of the current day.)
    printf 'APT::Periodic::Update-Package-Lists "always";\nAPT::Periodic::Unattended-Upgrade "always";\n' \
        | sudo tee "$_auto_upgrades_conf" > /dev/null

    # Override systemd timers to run every 3 hours:
    #   package list refresh at 00:00, 03:00, ... 21:00
    #   upgrades applied at     00:30, 03:30, ... 21:30
    sudo mkdir -p "$_update_timer_override_dir" "$_timer_override_dir"
    printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* 00/3:00:00\nRandomizedDelaySec=0\n' \
        | sudo tee "$_update_timer_override_file" > /dev/null
    printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* 00/3:30:00\nRandomizedDelaySec=0\n' \
        | sudo tee "$_timer_override_file" > /dev/null

    sudo systemctl daemon-reload

    if [ -n "$_log_file" ]; then
        sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer | tee -a "$_log_file"
        sudo systemctl restart apt-daily.timer apt-daily-upgrade.timer
        systemctl list-timers 'apt-daily*' --no-pager | tee -a "$_log_file"
    else
        sudo systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
        sudo systemctl restart apt-daily.timer apt-daily-upgrade.timer
        systemctl list-timers 'apt-daily*' --no-pager
    fi

    printf "\n%s\n\n" "$(center_heading_text "Unattended Upgrades configured successfully")"
    [ -n "$_log_file" ] && log_answer "unattended-upgrades configured" "automated"

    # Dry-run to confirm config is valid and show what would be upgraded
    printf "%s\n\n" "$(center_heading_text "Dry-run: packages that would be upgraded")"
    [ -n "$_log_file" ] && log_answer "running unattended-upgrade dry-run" "automated"

    if [ -n "$_log_file" ]; then
        sudo unattended-upgrade --dry-run --debug 2>&1 | tee -a "$_log_file"
    else
        sudo unattended-upgrade --dry-run --debug 2>&1
    fi

    printf "\n%s\n\n" "$(center_heading_text "Dry-run complete — review output above")"

    wait_for_input "Press any key when you are ready to go to the next step..."

    [ -n "$_log_file" ] && log_answer "user clicked the key to get to next step" "acknowledged"

    _result="true"
}
