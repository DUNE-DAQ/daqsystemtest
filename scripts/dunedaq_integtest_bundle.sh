#!/bin/bash
# 10-Oct-2023, KAB

initial_integtest_list=()

# function to display usage hints
usage() {
    declare -r script_name=$(basename "$0")
    echo """
Usage:
"${script_name}" [option(s)]

Options:
    -h, --help : prints out usage information
    -s, --test-suite <list of test suites that will be run>
       - this can be the name of a single suite, e.g. \"core\"
       - it can be a pipe-delimited string with a list of test suite names, e.g. 'core|other'
       - each test suite name should match a suite defined in test_suites/, e.g., 'core'
       - the special value 'extended' will run all tests excluding those in the 'core' and 'broken' suites
    -r <list of repositories for which integtests will be run>
       - this can be the name of a single repo, e.g. \"daqsystemtest\"
       - it can be a pipe-delimited string with a list of repos, e.g. 'dfmodules|trigger'
       - it can have the special value of \"all\" - integtests in all repos will be run
       - it can have the special value of \"local\" - integtests in locally-cloned repos will be run
    -R <list of repositories to be excluded>
       - this can be the name of a single repo
       - it can be a pipe-delimited string with a list of repos, e.g. 'dfmodules|trigger'
    -k, --include <pipe-delimited string to select the tests that will be run ('egrep -i' match to test name)>
    -x, --exclude <pipe-delimited string to specify tests to be excluded ('egrep -i' match to test name)>
    -S <list of test suites to be excluded>
       - this can be the name of a single suite
       - it can be a pipe-delimited string with a list of suites, e.g. 'core|other'
    --random-subset <count> : randomly picks the specified number of tests from the results of -r/-k/-x
    --list-only : list the tests that match the requested patterns without running them
    --verbosity <level> : requested level of console messages, in range 1-6, where 1 is least, 6 is DRUNC debug
    --stop-on-failure : causes the script to stop when one of the integtests reports a failure
    --no-parallelism : prevents the tests within a given integtest from being run in parallel
    --tmpdir <dir> : specifies a root directory to use for test output, e.g. a directory instead of '/tmp'
    -n <number of times to run each individual test, default=1>
    -N <number of times to run the full set of selected tests, default=1>
    --log-retention-count <number of pytest log directories to keep>. This overrides the number from daqsystemtest/pytest.ini
    --log-retention-policy <all|failed|none>. pytest log directory retention policy. pytest default is 'all'
    --junit-xml : causes pytest to emit a junit xml file named <repo>_<test_name>_results.xml
    --pytest-options <options> : string with one or more dunedaq-specific command-line options to pass to Pytest
       - available options include the following:
         --dunerc-path <path> : Path to DUNE run control. Default is to search in \$PATH
         --skip-resource-checks : Whether to skip the node resource (CPU/Memory) checks for this test
         --process-manager-type <type> : The run control process manager type to use for this test, e.g. ssh-standalone
         --no-integtest-connsvc : Whether to disable the Connectivity Service for this test
         --remove-hdf5-files <choice> : 'always' forces files to be removed, 'never' forces files to be kept
         --dunerc-option <option-name> <option-value> : Repeatable, run control arguments without leading dashes
             for example, --dunerc-option log-level debug
       - example: --pytest-options \"--skip-resource-checks --process-manager-type ssh-standalone --dunerc-option no-override-logs\"

  For determining the initial set of tests that should be run, both test suites (-s) and requested
  repositories (-r) are supported. If both are specified, the super-set of the requested tests is
  determined. Then, the -R, -k, -x, and -S options are used to filter desired and unwanted tests.
"""
}

# function to report a problem with an invalid option value
invalid_option_value() {
    declare -r script_name=$(basename "$0")
    echo ""
    echo -e "\U0001F534 ERROR: Option '$1' requires an argument, but received '$2'"
    echo ">>> Reminder: running '${script_name} --help' will list the supported options"
    echo ""
}

# function to report a problem with an invalid numeric option value
invalid_numeric_option_value() {
    declare -r script_name=$(basename "$0")
    echo ""
    echo -e "\U0001F534 ERROR: Option '$1' requires a numeric argument, but received '$2'"
    echo ">>> Reminder: running '${script_name} --help' will list the supported options"
    echo ""
}

# function to report one or more unexpected command-line arguments
unexpected_command_arguments() {
    declare -r script_name=$(basename "$0")
    echo ""
    echo -e "\U0001F534 ERROR: ${script_name} received unexpected command-line argument(s): $@"
    echo ">>> Reminder: running '${script_name} --help' will list the supported options"
    echo ""
}

# append a value to a (potentially empty) pipe-delimited string variable
append_pipe_delimited() {
    local -n _target=$1
    _target="${_target:+${_target}|}$2"
}

# 29-Dec-2025, KAB: Determine if a non-standard pytest tmpdir has been specified
# in the linux shell environment in which this script is being run. We need to know
# this value in order to direct functionality in this script to the right place.
# A user-specified command-line value for the tmpdir over-rides the value determined here.
tmpdir_root=`dst_get_pytest_tmpdir`

GETOPT_TEMP=$(getopt -o hs:r:R:k:x:S:n:N: --long help,stop-on-failure,include:,exclude:,test-suite:,tmpdir:,verbosity:,random-subset:,list-only,pytest-options:,log-retention-count:,log-retention-policy:,junit-xml,no-parallelism -n "$0" -- "$@")
if [ $? -ne 0 ]; then
    usage
    exit 1
fi
eval set -- "$GETOPT_TEMP"

HERE="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
SUITE_DIR="${HERE}/test_suites"

let individual_test_requested_iterations=1
let full_set_requested_interations=1
let stop_on_failure=0
exit_nonzero=""
requested_suite_list=()
requested_repo_list=()
excluded_repo_names=""
requested_test_names=""
excluded_test_names=""
excluded_suite_list=()
log_retention_count_arg=""
log_retention_policy_arg=""
write_junit_xml="false"
let random_subset_count=0
only_list_tests=""
prevent_parallel_pytest=""
PYTEST_BASE_COMMAND=(pytest -s --tb=short)  # our core pytest command, with DAQ printout included and short pytest traceback
PYTEST_OPTIONS=()
BASEREL_PYTEST_SUMMARY_CHOICE="--no-summary"

while true; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -r)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]]; then
                invalid_option_value $1 $2
                exit 1
            fi
            # split a pipe-delimited string into individual elements, if needed
            IFS='|' read -ra tmp_list <<< "$2"
            for repo in "${tmp_list[@]}"; do
                read -rd '' trimmed <<< "$repo"
                requested_repo_list+=("${trimmed}")
            done
            shift 2
            ;;
        -R)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]]; then
                invalid_option_value $1 $2
                exit 1
            fi
            append_pipe_delimited excluded_repo_names "$2"
            shift 2
            ;;
        -k|--include)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]]; then
                invalid_option_value $1 $2
                exit 1
            fi
            append_pipe_delimited requested_test_names "$2"
            shift 2
            ;;
        -x|--exclude)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]]; then
                invalid_option_value $1 $2
                exit 1
            fi
            append_pipe_delimited excluded_test_names "$2"
            shift 2
            ;;
        -s|--test-suite)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]]; then
                invalid_option_value $1 $2
                exit 1
            fi
            # split a pipe-delimited string into individual elements, if needed
            IFS='|' read -ra tmp_list <<< "$2"
            for test_suite in "${tmp_list[@]}"; do
                read -rd '' trimmed <<< "$test_suite"
                if [[ "${trimmed}" == "extended" ]]; then
                    echo ""
                    echo "The \"extended\" test suite is being re-mapped to run all integtests except..."
                    echo "    the ones listed in the \"core\" and \"broken\" test suites."
                    requested_repo_list+=("all")
                    excluded_suite_list+=("core")
                    excluded_suite_list+=("broken")
                else
                    if [[ ! -r "${SUITE_DIR}/${trimmed}.txt" ]]; then
                        echo
                        echo -e "\U0001F534 ERROR: No test suite named \"${trimmed}\" found in \"${SUITE_DIR}\"; exiting..."
                        exit 1
                    else
                        requested_suite_list+=("${trimmed}")
                    fi
                fi
            done
            shift 2
            ;;
        -S)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]]; then
                invalid_option_value $1 $2
                exit 1
            fi
            # split a pipe-delimited string into individual elements, if needed
            IFS='|' read -ra tmp_list <<< "$2"
            for test_suite in "${tmp_list[@]}"; do
                read -rd '' trimmed <<< "$test_suite"
                if [[ ! -r "${SUITE_DIR}/${trimmed}.txt" ]]; then
                    echo
                    echo -e "\U0001F534 ERROR: No test suite named \"${trimmed}\" found in \"${SUITE_DIR}\"; exiting..."
                    exit 1
                fi
                excluded_suite_list+=("${trimmed}")
            done
            shift 2
            ;;
        -n)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]] || ! [[ $2 =~ ^[0-9]+$ ]]; then
                invalid_numeric_option_value $1 $2
                exit 1
            fi
            let individual_test_requested_iterations=$2
            shift 2
            ;;
        -N)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]] || ! [[ $2 =~ ^[0-9]+$ ]]; then
                invalid_numeric_option_value $1 $2
                exit 1
            fi
            let full_set_requested_interations=$2
            shift 2
            ;;
        --junit-xml)
            write_junit_xml="true"
            shift
            ;;
        --log-retention-count)
            if [[ "$2" =~ ^- ]] || ! [[ $2 =~ ^[0-9]+$ ]]; then
                invalid_numeric_option_value $1 $2
                exit 1
            fi
            PYTEST_BASE_COMMAND+=(-o "tmp_path_retention_count=$2")
            shift 2
            ;;
        --log-retention-policy)
            if [[ ! "$2" =~ ^(all|failed|none)$ ]]; then
                invalid_option_value $1 $2
                exit 1
            fi
            PYTEST_BASE_COMMAND+=(-o "tmp_path_retention_policy=$2")
            shift 2
            ;;
        --stop-on-failure)
            let stop_on_failure=1
            PYTEST_BASE_COMMAND+=(-x)  # add the -x option to our pytest command to have it exit on first error
            shift
            ;;
        --no-parallelism)
            prevent_parallel_pytest="yes"
            shift
            ;;
        --tmpdir)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]]; then
                invalid_option_value $1 $2
                exit 1
            fi
            tmpdir_root=$2
            export PYTEST_DEBUG_TEMPROOT=${tmpdir_root}
            shift 2
            ;;
        --verbosity)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]] || ! [[ $2 =~ ^[0-9]+$ ]]; then
                invalid_numeric_option_value $1 $2
                exit 1
            fi
            PYTEST_OPTIONS+=(--integtest-verbosity $2)
            let level=$2
            if [[ $level -ge 6 ]]; then
                # enable printout of Pytest 'skip' reasons and turn on drunc debugging
                PYTEST_OPTIONS+=(-rs --dunerc-option log-level debug)
                BASEREL_PYTEST_SUMMARY_CHOICE=""
            fi
            shift 2
            ;;
        --random-subset)
            # check that a valid value was passed to this option
            if [[ "$2" =~ ^- ]] || ! [[ $2 =~ ^[0-9]+$ ]]; then
                invalid_numeric_option_value $1 $2
                exit 1
            fi
            let random_subset_count=$2
            shift 2
            ;;
        --pytest-options)
            # use xargs to correctly parse substrings with spaces
            IFS=$'\n' read -rd '' -a the_list < <(xargs -n1 <<< "$2")
            PYTEST_OPTIONS+=("${the_list[@]}")
            shift 2
            ;;
        --list-only)
            only_list_tests="yes"
            shift
            ;;
        --)
            shift
            break
            ;;
    esac
done

# if any command-line arguments remain after all of the 'getopt' processing, that is
# a problem (since we don't expect any), so we let the user know.
if [ $# -ne 0 ]; then
    unexpected_command_arguments "$@"
    exit 1
fi

# remove any spurious spaces from test and repo name strings (these will be used in 'egrep' expressions)
requested_test_names=`echo ${requested_test_names} | sed 's/\s//g'`
excluded_test_names=`echo ${excluded_test_names} | sed 's/\s//g'`
excluded_repo_names=`echo ${excluded_repo_names} | sed 's/\s//g'`

# update the pytest command that we will use, if needed
if [[ "${#PYTEST_OPTIONS[@]}" -gt 0 ]]; then
    PYTEST_BASE_COMMAND+=("${PYTEST_OPTIONS[@]}" "--")  # Add the requested options to the pytest command
fi

# function to modify our PYTEST_COMMAND to parallize the running of the integtest, if possible
parallelize_if_possible() {
    if [[ -n "${prevent_parallel_pytest}" ]]; then
        return
    fi
    local -n command_elements=$1
    full_test_path=${command_elements[-1]}
    test_dir=`dirname ${full_test_path}`
    test_name=`basename ${full_test_path}`

    mp_string=`PYTHONPATH=${PYTHONPATH}:${test_dir} python -c "import importlib; tmp_mod=importlib.import_module(\"${test_name%.*}\"); tmp_mod.maximum_parallelism()" 2>/dev/null`
    let max_parallel=0+${mp_string:-0}
    if [[ ${max_parallel} -gt 1 ]]; then
        declare -r script_name=$(basename "$0")
        echo
        echo "*** ${test_name} will be run with ${max_parallel}-way parallelism."
        echo "*** The results of the tests will be printed out when all of them have finished."
        echo "*** (The '-no-parallelism' command-line option can be used to turn off parallel running.)"
        echo
        # Replace the "-s" in the pytest command with "-n <count> -rP".
        # Also, pre-pend "python -u" so that console output is displayed in a timely way.
        tmp_list=(python -u -m "${command_elements[@]:0:1}" "-n" "${max_parallel}" "-rP" "${command_elements[@]:2}")
        command_elements=(${tmp_list[@]})
    fi
}

# if no test suites and no requested repos were provided, we default to the 'core' test suite
if [[ "${#requested_suite_list[@]}" -eq 0 ]] && [[ "${#requested_repo_list[@]}" -eq 0 ]]; then
    requested_suite_list+=("core")
fi

# define functions and env vars that help manipulate lists of tests
source dst_set_integtest_env_vars.sh
source dst_functions_for_integtest_lists.sh

# function to look up a specified suite of tests
fetch_test_suite() {
    local -n target_list_ref=$1
    local suite="${2}"
    local suite_file="${SUITE_DIR}/${suite}.txt"
    local line=""
    local repos_in_suite=()
    local full_test_name

    while IFS="" read -r line || [ -n "$line" ]; do
        if [[ -z "$line" ]]; then continue; fi

        if [[ ! "$line" =~ ^[a-zA-Z-]+:[0-9a-zA-Z_-]+$ ]]; then
            printf '\U1f7e1 WARNING: %s\n' \
                "skipping malformed entry in ${suite_file}:" \
                "  ${line}" \
                "expected <repo_name>:<test_name>, with no trailing '.py' and no other whitespace
                " >&2
            continue
        fi

        full_test_name="`echo ${line} | sed 's,:,/,'`.py"
        target_list_ref+=($full_test_name)
        repo_name=`dirname ${full_test_name}`
        repos_in_suite+=($repo_name)

    done < "${suite_file}"

    # verify that each of the tests actually exists
    if [[ "${#target_list_ref[@]}" -gt 0 ]]; then
        available_integtest_list=(`list_available_integtests.sh ${repos_in_suite[@]} 2>/dev/null`)
        local idx
        for idx in "${!target_list_ref[@]}"; do
            full_test_name="${target_list_ref[$idx]}"
            if ! string_in_list "${full_test_name}" "${available_integtest_list[@]}"; then
                printf '\U1f7e1 WARNING: %s\n' \
                       "requested integration test \"${full_test_name}\" in test suite:" \
                       "${suite_file}" \
                       "was not found in the list of available tests. Skipping this integtest.
                " >&2
                unset 'target_list_ref[idx]'
            fi
        done
        # re-index the array to remove gaps
        target_list_ref=("${target_list_ref[@]}")
    fi
}

# if one or more test suite names were provided, load those tests first
if [[ "${#requested_suite_list[@]}" -gt 0 ]]; then
    tmp_string=`echo "${requested_suite_list[@]}" | sed 's/ /, /'g`
    echo ""
    echo "Fetching the list of integtests from the \"${tmp_string}\" suite(s)..."
    for test_suite in "${requested_suite_list[@]}"; do
        tmp_suite_list=()
        fetch_test_suite tmp_suite_list "$test_suite"
        add_unique_elements_to_list initial_integtest_list tmp_suite_list
    done
fi

# if one or more repo names were provided, also load those
if [[ "${#requested_repo_list[@]}" -gt 0 ]]; then

    tmp_string=`echo "${requested_repo_list[@]}" | sed 's/ /, /'g`
    optional_article=""
    if ! string_in_list "all" "${requested_repo_list[@]}" && \
            ! string_in_list "local" "${requested_repo_list[@]}"; then
        optional_article=" the"
    fi
    if [[ "${#requested_suite_list[@]}" -gt 0 ]]; then
        echo ""
        echo "Adding integtests from${optional_article} \"${tmp_string}\" repo(s)..."
    else
        echo ""
        echo "Fetching integtests for${optional_article} \"${tmp_string}\" repo(s)..."
    fi

    if [[ -z "${excluded_repo_names}" ]]; then
        tmp_integtest_list=(`list_available_integtests.sh ${requested_repo_list[@]} 2>/dev/null`)
    else
        tmp_integtest_list=(`list_available_integtests.sh ${requested_repo_list[@]} -x "${excluded_repo_names}" 2>/dev/null`)
    fi
    add_unique_elements_to_list initial_integtest_list tmp_integtest_list
fi

if [[ ${#initial_integtest_list[@]} -eq 0 ]]; then
    echo ""
    echo "*** No integtests were found in the \"${requested_repo_list[@]}\" repo(s) [with \"${excluded_repo_names}\" repos excluded]."
    echo ""
    exit 3
fi

# check if the numad daemon is running
numad_grep_output=`ps -ef | grep numad | grep -v grep`
if [[ -n "${numad_grep_output}" ]]; then
    echo "*********************************************************************"
    echo "*** DANGER, DANGER, 'numad' appears to be running on this computer!"
    echo "*** 'ps' output:  ${numad_grep_output}"
    echo "*** <ctrl-c> now if you want to abort this testing."
    echo "*********************************************************************"
    sleep 3
fi

# other setup
INITIAL_TIMESTAMP=`date '+%Y%m%d%H%M%S'`
# 30-Dec-2025, KAB: check that the specified tmpdir exists and is writeable
if [[ ! -d ${tmpdir_root} ]]; then
    echo ""
    echo -e "\U0001F534 ERROR: Pytest output directory \"${tmpdir_root}\" does not exist."
    echo ""
    exit 1
fi
if [[ ! -w ${tmpdir_root} ]]; then
    echo ""
    echo -e "\U0001F534 ERROR: Pytest output directory \"${tmpdir_root}\" is not writeable in the current environment."
    echo ""
    exit 1
fi
pytest_user_dir=${tmpdir_root}/pytest-of-${USER}
mkdir -p ${pytest_user_dir}
ITGRUNNER_LOG_FILE="${pytest_user_dir}/dunedaq_integtest_bundle_${INITIAL_TIMESTAMP}.log"
CURRENT_PID=$$

# do the first level of test filtering
filtered_integtest_list=(${initial_integtest_list[@]})
if [[ -n "${excluded_repo_names}" ]]; then
    tmp_string=`echo ${excluded_repo_names} | sed 's/|/, /g'`
    echo ""
    echo "Excluding integtests from \"${tmp_string}\" repo(s)..."
    IFS='|' read -ra excluded_repo_list <<< "$excluded_repo_names"
    remove_tests_by_repo filtered_integtest_list excluded_repo_list
fi
if [[ -n "${excluded_test_names}" ]]; then
    remove_tests_with_egrep filtered_integtest_list excluded_test_names
fi
if [[ -n "${requested_test_names}" ]]; then
    filter_tests_with_egrep filtered_integtest_list requested_test_names
fi

# filter on excluded test suites
if [[ "${#excluded_suite_list[@]}" -gt 0 ]]; then
    tmp_string=`echo "${excluded_suite_list[@]}" | sed 's/ /, /'g`
    echo ""
    echo "Excluding integtests from the \"${tmp_string}\" suite(s)..."
    for test_suite in "${excluded_suite_list[@]}"; do
        tmp_suite_list=()
        fetch_test_suite tmp_suite_list "$test_suite"
        remove_elements_from_list filtered_integtest_list tmp_suite_list
    done
fi

# reduce the list of tests to a random subset, if requested
if [[ $random_subset_count -gt 0 ]]; then
    filtered_integtest_list=($(shuf -n "$random_subset_count" -e "${filtered_integtest_list[@]}"))
fi

# check if any tests remain; provide hints to the user if not
if [[ ${#filtered_integtest_list[@]} -eq 0 ]]; then
    matching_integtest_list=()
    if  [[ -n "${requested_test_names}" ]]; then
        echo "...Looking for integtests..."
        full_integtest_list=(`list_available_integtests.sh 2>/dev/null`)
        for repo_test in "${full_integtest_list[@]}"; do
            test_name=`basename ${repo_test}`
            match_string=`echo ${test_name} | egrep ${requested_test_names}`
            if [[ -n "${match_string}" ]]; then
                matching_integtest_list+=(${repo_test})
            fi
        done
    fi
    echo ""
    echo "*** No integtests were found that matched the specified command-line options."
    if [[ ${#matching_integtest_list[@]} -gt 0 ]]; then
        sleep 1
        repo_name=`dirname ${matching_integtest_list[0]}`
        test_name=`basename ${matching_integtest_list[0]}`
        echo ""
        echo "*** Consider adding '-r ${repo_name}' to the option list to pick up the '${test_name}' test."
        if [[ ${#matching_integtest_list[@]} -gt 1 ]]; then
            for match in "${matching_integtest_list[@]:1}"; do
                repo_name=`dirname ${match}`
                test_name=`basename ${match}`
                echo "*** And/or '-r ${repo_name}' to pick up the '${test_name}' test."
            done
            echo "*** Or '-r all' to pick up all of these tests."
        fi
    fi
    sleep 1
    echo ""
    echo "*** 'list_available_integtests.sh' will list all available tests."
    echo ""
    exit 5
fi

if [[ -n "$only_list_tests" ]]; then
    let idx=0
    echo ""
    echo "The following tests will be run:"
    for FULL_TEST_NAME in "${filtered_integtest_list[@]}"; do
        let idx+=1
        echo "  ${idx} ${FULL_TEST_NAME}"
    done
    exit 0
fi
let number_of_individual_tests=${#filtered_integtest_list[@]}
let total_number_of_tests=${number_of_individual_tests}*${individual_test_requested_iterations}*${full_set_requested_interations}

# Removes the ANSI characters associated with formatting, including color coding and font styling
CaptureOutputNoANSI() {
    tee -a >(sed -u 's/\x1b\[[0-9;]*m//g' >> "$1")
}
# Captures the output to the specified file, without changing the output
CaptureOutput() {
    tee -a $1
}

# run the tests
let overall_test_index=0  # this is only used for user feedback
let full_set_loop_count=0
while [[ ${full_set_loop_count} -lt ${full_set_requested_interations} ]]; do
    let test_index=0
    for FULL_TEST_NAME in "${filtered_integtest_list[@]}"; do
        test_repo=`dirname ${FULL_TEST_NAME}`
        test_name=`basename ${FULL_TEST_NAME}`
        CURRENT_TIMESTAMP=`date '+%Y%m%d%H%M%S'`
        # 15-Dec-2025, KAB: added the export of the following enviromental variable.  This is used
        # by the integrationtest infrastructure to put a bread-crumb file in the directory where
        # the test results are located.  That file, in turn, allows this script to find the directory
        # for the current test, and make a copy of it if the test fails.
        export DUNEDAQ_INTEGTEST_BUNDLE_INFO="${INITIAL_TIMESTAMP};${CURRENT_PID};${CURRENT_TIMESTAMP}"
        let individual_loop_count=0
        while [[ ${individual_loop_count} -lt ${individual_test_requested_iterations} ]]; do
            let overall_test_index=${overall_test_index}+1
            echo ""
            echo -e "\U0001F535 \033[0;34mStarting test ${overall_test_index} of ${total_number_of_tests}...\033[0m \U0001F535" | CaptureOutput ${ITGRUNNER_LOG_FILE}

            echo -e "\u2B95 \033[0;1mRunning ${FULL_TEST_NAME}\033[0m \u2B05" | CaptureOutput ${ITGRUNNER_LOG_FILE}
            PYTEST_COMMAND=("${PYTEST_BASE_COMMAND[@]}")

            if [[ "$write_junit_xml" == "true" ]]; then
                if [[ "${PYTEST_COMMAND[-1]}" == "--" ]]; then
                    unset 'PYTEST_COMMAND[-1]'
                fi
                PYTEST_COMMAND+=("--junit-xml=${test_repo}_${test_name%.py}_results.xml" "--")
            fi

            # determine the repository type, to help determine where to look for the test
            repo_type="`get_repo_type.sh ${test_repo}`"

            # handle tests in Python repositories
            if [[ "${repo_type}" == "Python" ]]; then

                if [[ -n "${DST_LOCAL_PYTHON_VENV_DIR}" ]]; then
                    if [[ -e "${DST_LOCAL_PYTHON_VENV_DIR}/${test_repo}/integtest/${test_name}" ]] && \
                       [[ -e "${DST_LOCAL_PYTHON_SOURCE_DIR}/${test_repo}/src/${test_repo}/integtest/${test_name}" ]] && \
                       [[ -n "`diff ${DST_LOCAL_PYTHON_VENV_DIR}/${test_repo}/integtest/${test_name} ${DST_LOCAL_PYTHON_SOURCE_DIR}/${test_repo}/src/${test_repo}/integtest/${test_name}`" ]]; then
                        echo ""
                        echo -e "\U1f7e1 WARNING: The version of ${test_name} in" | CaptureOutput ${ITGRUNNER_LOG_FILE}
                        echo -e "\U1f7e1 WARNING: ${DST_LOCAL_PYTHON_SOURCE_DIR}/${test_repo}/src/${test_repo}/integtest" | CaptureOutput ${ITGRUNNER_LOG_FILE}
                        echo -e "\U1f7e1 WARNING: does not match the version found in the local Python virtual environment (.venv dir)." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                        echo -e "\U1f7e1 WARNING: This can happen when the Python package needs to be (re?)installed locally." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                        echo -e "\U1f7e1 WARNING: Please try re-installing ${test_repo} (e.g. 'pip install .') or re-running 'dbt-build'." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                    elif [[ -e "${DST_LOCAL_PYTHON_VENV_DIR}/${test_repo}/integtest/${test_name}" ]]; then
                        PYTEST_COMMAND+=(${DST_LOCAL_PYTHON_VENV_DIR}/${test_repo}/integtest/${test_name})
                        parallelize_if_possible PYTEST_COMMAND
                        "${PYTEST_COMMAND[@]}" | CaptureOutputNoANSI ${ITGRUNNER_LOG_FILE}
                    else
                        echo ""
                        echo -e "\U1f7e1 WARNING: ${test_name} was not found in the local Python virtual environment (.venv dir)." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                        echo -e "\U1f7e1 WARNING: This can happen when the Python package needs to be (re?)installed locally, or when" | CaptureOutput ${ITGRUNNER_LOG_FILE}
                        echo -e "\U1f7e1 WARNING: it has been installed with the '-e' option. Please try re-installing the ${test_repo}" | CaptureOutput ${ITGRUNNER_LOG_FILE}
                        echo -e "\U1f7e1 WARNING: package without the '-e' option (e.g. 'pip install .') or re-running 'dbt-build'." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                    fi

                elif [[ -n "${DST_BASEREL_PYTHON_VENV_DIR}" ]] && \
                     [[ -e "${DST_BASEREL_PYTHON_VENV_DIR}/${test_repo}/integtest/${test_name}" ]]; then
                    # remove any trailing "--" in PYTEST_COMMAND since we are adding more pytest options here
                    if [[ "${PYTEST_COMMAND[-1]}" == "--" ]]; then
                        unset 'PYTEST_COMMAND[-1]'
                    fi
                    PYTEST_COMMAND+=(-p no:cacheprovider ${BASEREL_PYTEST_SUMMARY_CHOICE} ${DST_BASEREL_PYTHON_VENV_DIR}/${test_repo}/integtest/${test_name})
                    parallelize_if_possible PYTEST_COMMAND
                    "${PYTEST_COMMAND[@]}" | CaptureOutputNoANSI ${ITGRUNNER_LOG_FILE}

                else
                    echo ""
                    echo -e "\U0001F534 ERROR: Unable to find ${test_name} in the ${test_repo} (Python) repo." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                    echo -e "\U0001F534 ERROR: This should not have happened. Please contact daqsystemtest developers." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                fi

            # handle tests in C++ repositories
            elif [[ "${repo_type}" == "CPP" ]]; then

                if [[ -n "${DST_LOCAL_CPP_SOURCE_DIR}" ]] && \
                   [[ -e "${DST_LOCAL_CPP_SOURCE_DIR}/${test_repo}/integtest/${test_name}" ]]; then
                    PYTEST_COMMAND+=(${DST_LOCAL_CPP_SOURCE_DIR}/${test_repo}/integtest/${test_name})
                    parallelize_if_possible PYTEST_COMMAND
                    "${PYTEST_COMMAND[@]}" | CaptureOutputNoANSI ${ITGRUNNER_LOG_FILE}
                elif [[ -n "${DST_BASEREL_CPP_SOURCE_DIR}" ]] && \
                     [[ -e "${DST_BASEREL_CPP_SOURCE_DIR}/${test_repo}/integtest/${test_name}" ]]; then
                    # remove any trailing "--" in PYTEST_COMMAND since we are adding more pytest options here
                    if [[ "${PYTEST_COMMAND[-1]}" == "--" ]]; then
                        unset 'PYTEST_COMMAND[-1]'
                    fi
                    PYTEST_COMMAND+=(-p no:cacheprovider ${BASEREL_PYTEST_SUMMARY_CHOICE} ${DST_BASEREL_CPP_SOURCE_DIR}/${test_repo}/integtest/${test_name})
                    parallelize_if_possible PYTEST_COMMAND
                    "${PYTEST_COMMAND[@]}" | CaptureOutputNoANSI ${ITGRUNNER_LOG_FILE}

                else
                    echo ""
                    echo -e "\U0001F534 ERROR: Unable to find ${test_name} in the ${test_repo} (C++) repo." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                    echo -e "\U0001F534 ERROR: This should not have happened. Please contact daqsystemtest developers." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                fi

            else
                echo ""
                echo -e "\U0001F534 ERROR: Unexpected repo type for the '${test_repo}' repo: \"${repo_type}\"." | CaptureOutput ${ITGRUNNER_LOG_FILE}
                echo -e "\U0001F534 ERROR: This should not have happened. Please contact daqsystemtest developers." | CaptureOutput ${ITGRUNNER_LOG_FILE}
            fi
            let pytest_return_code=${PIPESTATUS[0]}

            let individual_loop_count=${individual_loop_count}+1

            # check if the test failed
            # - return code 0 is success, 5 is "No tests were collected"
            if [[ ${pytest_return_code} -ne 0 ]] && [[ ${pytest_return_code} -ne 5 ]]; then
                # 15-Dec-2025, KAB: if the test failed for a reason other than it
                # couldn't be found, make a copy of the pytest directory. This allows
                # testers to take a look at the results within a reasonable time frame.
                # (If we can't find the "jq" JSON utility, we simply note that fact
                # and continue.)
                # This code makes use of a bread-crumb file that is created by the
                # integrationtest infrastructure.
                # Return code 4 indicates a pytest command line usage error.
                if [[ ${pytest_return_code} -ne 4 ]]; then
                    if [[ -z "$exit_nonzero" ]]; then
                        exit_nonzero="true"
                    fi
                    if [[ -n "`which jq 2>/dev/null`" ]]; then
                        current_pytest_rundir=""
                        mapfile -t bundle_info_files < <(find "${pytest_user_dir}" -type f -name "bundle_script_info.json" -printf '%T@ %p\n' | grep -v 'failed-' | sort -nr | awk '{print $2}')
                        for info_file in "${bundle_info_files[@]}"; do
                            script_start_time=`jq -r .bundle_script_start_time ${info_file}`
                            script_pid=`jq -r .bundle_script_process_id ${info_file}`
                            individual_test_start_time=`jq -r .individual_test_start_time ${info_file}`
                            if [[ ${script_start_time} -eq ${INITIAL_TIMESTAMP} ]] && \
                               [[ ${script_pid} -eq ${CURRENT_PID} ]] && \
                               [[ ${individual_test_start_time} -eq ${CURRENT_TIMESTAMP} ]]; then
                                current_pytest_rundir=`dirname $info_file`
                                break
                            fi
                        done

                        was_successfully_copied=""
                        if [[ -n "${current_pytest_rundir}" ]]; then
                            current_pytest_instance="`echo ${current_pytest_rundir} | sed \"s,${pytest_user_dir},,\" | cut -d'/' -f2`"
                            pytest_tmpdir=${pytest_user_dir}/${current_pytest_instance}
                            if [[ -n "${pytest_tmpdir}" ]]; then
                                pytest_rootdir=`echo ${pytest_tmpdir} | xargs -r dirname`
                                pytest_basedir=`echo ${pytest_tmpdir} | xargs -r basename`
                                if [[ -n "${pytest_rootdir}" ]] && [[ -n "${pytest_basedir}" ]]; then
                                    new_dir="${pytest_rootdir}/failed-${pytest_basedir}"
                                    echo ""
                                    echo -e "\U1F535 Copying the files from failed test ${pytest_tmpdir} to ${new_dir}. \U1F535"
                                    echo -e "\U1F535 Please note that copied directories from failed tests typically get cleaned up after 26 hours, \U1F535"
                                    echo -e "\U1F535 or when 10 newer failures happen, whichever comes first. \U1F535"
                                    # 15-Oct-2026, KAB: added use of rsync with a size limit to avoid
                                    # copying large files (e.g. large HDF5 data files)
                                    if [[ -n "`which rsync 2>/dev/null`" ]]; then
                                        rsync -a --max-size=200m "${pytest_tmpdir}/" "${new_dir}"
                                    else
                                        cp -pR "${pytest_tmpdir}" "${new_dir}"
                                    fi
                                    if [[ $? == 0 ]]; then
                                        was_successfully_copied="yes"
                                        # 18-Dec-2025, KAB: added the removal of the "current" symbolic links
                                        # from inside the copied directory (since they get broken in the copying)
                                        find ${new_dir} -type l -print | grep current | xargs -r rm -f
                                        # 15-Oct-2026, KAB: set permissions so that others can see files from failed tests
                                        find ${new_dir} -type d -print | xargs -r chmod go+rx
                                        chmod go+rx ${new_dir}/..
                                    fi
                                fi
                            fi
                        fi
                        if [[ -z "${was_successfully_copied}" ]]; then
                            echo ""
                            echo -e "\U1f7e1 WARNING: Unable to copy the pytest directory for this failed test (${current_pytest_rundir}). \U1f7e1"
                        fi
                    else
                        echo ""
                        echo -e "\U1f7e1 WARNING: Unable to find the 'jq' utility which is needed to help identify which pytest directory to copy for this failed test. \U1f7e1"
                    fi

                    # remove stale and surplus directories from failed tests
                    test_dirs_to_remove=()
                    mapfile -t all_failed_test_dirs < <(find ${pytest_user_dir} -maxdepth 1 -type d -printf '%T@ %p\n' | sort -nr | awk '{print $2}' | grep 'failed-')
                    surplus_dirs=("${all_failed_test_dirs[@]:10}")
                    for test_dir in "${surplus_dirs[@]}"; do
                        test_dirs_to_remove+=(${test_dir})
                    done
                    stale_failed_test_dirs=(`find ${pytest_user_dir} -maxdepth 1 -type d -name 'failed-*' -cmin +1560 -print`)
                    for test_dir in "${stale_failed_test_dirs[@]}"; do
                        test_dirs_to_remove+=(${test_dir})
                    done
                    if [[ ${#test_dirs_to_remove[@]} -gt 0 ]];then
                        echo ""
                        echo -e "\U1F535 Removing ${#test_dirs_to_remove[@]} old failed test directory(ies). \U1F535"
                        for test_dir in "${test_dirs_to_remove[@]}"; do
                            if [[ -e "${test_dir}" ]]; then
                                rm -rf "${test_dir}"
                            fi
                        done
                    fi
                fi

                # exit out of this script if the user has requested that we stop on a failure
                if [[ ${stop_on_failure} -gt 0 ]]; then
                    break 3
                fi
            fi
        done
        let test_index=${test_index}+1
    done

    let full_set_loop_count=${full_set_loop_count}+1
done

# print out summary information
echo ""                                                   | CaptureOutput ${ITGRUNNER_LOG_FILE}
echo "+++++++++++++++++++++++++++++++++++++++++++++++++"  | CaptureOutput ${ITGRUNNER_LOG_FILE}
echo "++++++++++++++++++++ SUMMARY ++++++++++++++++++++"  | CaptureOutput ${ITGRUNNER_LOG_FILE}
echo "+++++++++++++++++++++++++++++++++++++++++++++++++"  | CaptureOutput ${ITGRUNNER_LOG_FILE}
echo ""                                                   | CaptureOutput ${ITGRUNNER_LOG_FILE}
date                                                      | CaptureOutput ${ITGRUNNER_LOG_FILE}
echo "Log file is: ${ITGRUNNER_LOG_FILE}"                 | CaptureOutput ${ITGRUNNER_LOG_FILE}
echo ""                                                   | CaptureOutput ${ITGRUNNER_LOG_FILE}
summary_string="`egrep $'=====|\u2B95|\U1f7e1 WARNING|\U0001F534 ERROR' ${ITGRUNNER_LOG_FILE} | egrep ' in |Running|WARNING|ERROR'`"
colorized_summary_string="`echo \"${summary_string}\" | sed 's/passed/passed \\\\U2705/' | sed 's/failed/failed \\\\U274c/' | sed 's/warning/warning \\\\U274c/' | sed 's/\(errors\?\)/\1 \\\\U1F6A8/' | sed 's/no tests ran/no tests ran \\\\U1F6A8/' | sed 's/skipped/skipped \\\\U1f7e1/' | sed 's/deselected/deselected \\\\U1f7e1/'`"
echo -e "${colorized_summary_string}" | CaptureOutput ${ITGRUNNER_LOG_FILE}

# check again if the numad daemon is running
numad_grep_output=`ps -ef | grep numad | grep -v grep`
if [[ -n "${numad_grep_output}" ]]; then
    echo ""                                                                                 | CaptureOutput ${ITGRUNNER_LOG_FILE}
    echo "********************************************************************************" | CaptureOutput ${ITGRUNNER_LOG_FILE}
    echo "*** WARNING: 'numad' appears to be running on this computer!"                     | CaptureOutput ${ITGRUNNER_LOG_FILE}
    echo "*** 'ps' output:  ${numad_grep_output}"                                           | CaptureOutput ${ITGRUNNER_LOG_FILE}
    echo "*** This daemon can adversely affect the running of these tests, especially ones" | CaptureOutput ${ITGRUNNER_LOG_FILE}
    echo "*** that are resource intensive in the Readout Apps. This is because numad moves" | CaptureOutput ${ITGRUNNER_LOG_FILE}
    echo "*** processes (threads?) to different cores/numa nodes periodically, and that"    | CaptureOutput ${ITGRUNNER_LOG_FILE}
    echo "*** context switch can disrupt the stable running of the DAQ processes."          | CaptureOutput ${ITGRUNNER_LOG_FILE}
    echo "********************************************************************************" | CaptureOutput ${ITGRUNNER_LOG_FILE}
fi

if [[ "${exit_nonzero}" == "true" ]]; then
    exit 1
fi

echo ""

