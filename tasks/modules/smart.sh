#!/bin/bash

#########################################
## DO NOT EXECUTE THIS SCRIPT DIRECTLY ##
#########################################

# Discards keys pressed while output was scrolling, so they cannot answer the
# next prompt.
_smart_flush_input() {
    [ -t 0 ] || return 0
    while read -r -s -t 0.1 -n 10000; do :; done
}

# Succeeds while the disk reports that a self-test is still running.
_smart_test_running() {
    sudo smartctl -a "$1" | grep -iE 'self[- ]test.*in progress' \
        | grep -qiv 'no self-test in progress'
}

# Holds the operator on a running test until they explicitly choose to continue.
# Usage: _smart_wait_for_test <device> <test_name> <next_label> <log_file>
_smart_wait_for_test() {
    local _device="$1" _name="$2" _next="$3" _log="$4"
    local _answer _confirm

    while true; do
        printf "\n%s SMART test:\n" "$_name"
        printf "1) check status\n"
        printf "2) continue to %s\n\n" "$_next"

        _smart_flush_input
        read -r -p "Possible answers (1/2): " _answer || return 1

        case $_answer in
        1)
            printf "\n$(center_heading_text "${_name} SMART Tests output below")\n\n"
            sudo smartctl -a "$_device" | tee -a "$_log"
            printf "\n$(center_heading_text "${_name} SMART Tests output above")\n"
            ;;
        2)
            if _smart_test_running "$_device"; then
                printf "\nThe %s test is STILL RUNNING.\n" "$_name"
                _smart_flush_input
                read -r -p "Type 'skip' to continue without its result: " _confirm || return 1
                [ "$_confirm" = "skip" ] || continue
                log_answer "${_name} SMART Tests" "skipped while still running"
            else
                log_answer "completed ${_name} SMART Tests" "yes"
            fi
            return 0
            ;;
        *) printf "Invalid answer, please enter (1/2)\n" ;;
        esac
    done
}

# Runs SMART disk diagnostics: collects current info, short test, and long test.
# Offers a skip option for virtualised servers where SMART data is unavailable.
#
# Usage: smart_disk_check <return_var>
#   return_var  Name of the caller's variable to set to "true" or "false"
smart_disk_check() {
    local -n _result="${1}"

    clear

    local description_text_array=(
    #    ++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++++
        "$(center_heading_text "Start SMART Disk check")\n\n"
        "We will run SMART disk diagnostics. Please review the results\n"
        "and report any findings on the wiki.\n\n"
        "Are you running a virtualised Server aka VPS?\n\n"
        "1) yes (skip)\n"
        "2) no\n"
    )

    print_message_array "${main_banner_text_array[@]}"
    print_message_array "${task_description_text_array[@]}"
    print_message_array "${description_text_array[@]}"

    read -p "Possible answers (1/2): " smart_answer

    shopt -u nocasematch
    case $smart_answer in
    1)
        clear_lines 1
        _result="true"
        log_answer "Skipping SMART Information collection" "yes"
        ;;
    2)
        # Collect current SMART info
        clear
        log_answer "Started SMART Information collection" "yes"

        printf "$(center_heading_text "SMART Information collection output below")\n\n"

        sudo smartctl -a /dev/sda | tee -a "$logDir/SMART/info/log-$maintenance_start_time.log"

        printf "\n$(center_heading_text "SMART Information collection output above")\n\n"

        wait_for_input "Press any key when you finished copying the info above..."
        clear

        log_answer "completed SMART Information collection" "yes"

        # Collect Short SMART test
        ## initiate short test
        sudo smartctl -t short /dev/sda | tee -a "$logDir/SMART/short/log-$maintenance_start_time.log"
        log_answer "Started Short SMART Tests" "yes"

        _smart_wait_for_test /dev/sda "Short" "the long test" \
            "$logDir/SMART/short/log-$maintenance_start_time.log" || return
        clear

        # Collect Long SMART test
        ## initiate long test
        sudo smartctl -t long /dev/sda | tee -a "$logDir/SMART/long/log-$maintenance_start_time.log"
        log_answer "Started Long SMART Tests" "yes"

        _smart_wait_for_test /dev/sda "Long" "the next step" \
            "$logDir/SMART/long/log-$maintenance_start_time.log" || return

        _result="true"
        ;;
    *) echo "Invalid answer, please enter (1/2)" ;;
    esac
}
