#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Local CI Security & Quality Scanner
# Installs open-source scanners (Gitleaks, Hadolint, Trivy, Bandit, pip-audit,
# Flake8) into a local directory and exposes them on the system PATH
# (/usr/local/bin and ~/.bashrc) before running them against the local repo.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(pwd)"

# If invoked from a parent workspace rather than inside a repo, allow fallback to SCRIPT_DIR
if [[ ! -f "${REPO_DIR}/requirements.txt" && ! -f "${REPO_DIR}/package.json" && ! -f "${REPO_DIR}/devops-configs/ci-config/ci.yaml" ]]; then
    if [[ -f "${SCRIPT_DIR}/requirements.txt" || -f "${SCRIPT_DIR}/package.json" || -f "${SCRIPT_DIR}/devops-configs/ci-config/ci.yaml" ]]; then
        REPO_DIR="${SCRIPT_DIR}"
    fi
fi

# Reuse existing shared .local-tools if available, otherwise install in ~/.local-tools or repo .local-tools
if [[ -d "${HOME}/Code/.local-tools" ]]; then
    TOOLS_DIR="${HOME}/Code/.local-tools"
elif [[ -d "${SCRIPT_DIR}/.local-tools" ]]; then
    TOOLS_DIR="${SCRIPT_DIR}/.local-tools"
else
    TOOLS_DIR="${REPO_DIR}/.local-tools"
fi

BIN_DIR="${TOOLS_DIR}/bin"
VENV_DIR="${TOOLS_DIR}/venv"
SYSTEM_BIN_DIR="/usr/local/bin"

mkdir -p "${BIN_DIR}"
export PATH="${BIN_DIR}:${VENV_DIR}/bin:${SYSTEM_BIN_DIR}:${PATH}"

# Colors for terminal output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${BLUE}==> $1${NC}"; }
log_ok()    { echo -e "${GREEN}[PASS] $1${NC}"; }
log_warn()  { echo -e "${YELLOW}[WARN] $1${NC}"; }
log_err()   { echo -e "${RED}[FAIL] $1${NC}"; }

# Detect OS and Architecture
OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"
case "${ARCH}" in
    x86_64)  ARCH_GITLEAKS="x64"; ARCH_HADOLINT="x86_64"; ARCH_TRIVY="64bit" ;;
    aarch64|arm64) ARCH_GITLEAKS="arm64"; ARCH_HADOLINT="arm64"; ARCH_TRIVY="ARM64" ;;
    *) echo "Unsupported architecture: ${ARCH}" >&2; exit 1 ;;
esac

INSTALL_ONLY=false
SCAN_ONLY=false
BUILD_AND_SCAN_IMAGES=false
TECH_STACK=""
REPORT_MD="${REPO_DIR}/security_scan_report.md"
REPORT_HTML="${REPO_DIR}/security_scan_report.html"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--tech <python3|node22>] [OPTIONS]
   or: $(basename "$0") [<python3|node22>] [OPTIONS]

Optional Parameter (auto-detected when run inside a repo folder):
  -t, --tech <python3|node22>   Technology stack to scan ('python3' for cicd-backend, 'node22' for cicd-frontend)

Options:
  --install-only                Only install the scanning tools; do not run scans
  --scan-only                   Only run scans (assumes tools are already installed)
  --with-images                 Also build local Docker image and scan it with Trivy
  -h, --help                    Show this help message

Outputs:
  Generates Markdown (${REPORT_MD}) and HTML (${REPORT_HTML}) reports in the repo directory.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        python3|node22)
            TECH_STACK="$1"
            ;;
        -t|--tech)
            shift
            TECH_STACK="${1:-}"
            ;;
        --tech=*)
            TECH_STACK="${1#*=}"
            ;;
        --install-only) INSTALL_ONLY=true ;;
        --scan-only)    SCAN_ONLY=true ;;
        --with-images)  BUILD_AND_SCAN_IMAGES=true ;;
        -h|--help)      usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
    shift
done

# Auto-detect TECH_STACK from the current repo folder if not explicitly passed
if [[ -z "${TECH_STACK}" ]]; then
    if [[ -f "${REPO_DIR}/devops-configs/ci-config/ci.yaml" ]]; then
        TECH_STACK="$(awk -F': *' '/^technology:/ {print $2}' "${REPO_DIR}/devops-configs/ci-config/ci.yaml" | tr -d '[:space:]')"
    elif [[ -f "${REPO_DIR}/requirements.txt" || -f "${REPO_DIR}/main.py" ]]; then
        TECH_STACK="python3"
    elif [[ -f "${REPO_DIR}/package.json" || -f "${REPO_DIR}/server.js" ]]; then
        TECH_STACK="node22"
    fi
fi

# Resolve target service directory (defaults to current repo directory)
SERVICE_DIR="${REPO_DIR}"
if [[ "${INSTALL_ONLY}" == "false" ]]; then
    if [[ "${TECH_STACK}" != "python3" && "${TECH_STACK}" != "node22" ]]; then
        echo "Error: Could not detect technology stack in ${REPO_DIR}. Specify 'python3' or 'node22'." >&2
        echo "" >&2
        usage
        exit 1
    fi

    # If run from a parent workspace containing cicd-backend / cicd-frontend, resolve subfolder
    if [[ "${TECH_STACK}" == "python3" && ! -f "${SERVICE_DIR}/requirements.txt" && -d "${REPO_DIR}/cicd-backend" ]]; then
        SERVICE_DIR="${REPO_DIR}/cicd-backend"
    elif [[ "${TECH_STACK}" == "node22" && ! -f "${SERVICE_DIR}/package.json" && -d "${REPO_DIR}/cicd-frontend" ]]; then
        SERVICE_DIR="${REPO_DIR}/cicd-frontend"
    fi

    SERVICE_NAME="$(basename "${SERVICE_DIR}")"
    REPORT_MD="${SERVICE_DIR}/security_scan_report_${TECH_STACK}.md"
    REPORT_HTML="${SERVICE_DIR}/security_scan_report_${TECH_STACK}.html"
fi

# ------------------------------------------------------------------------------
# 1. Installation Phase
# ------------------------------------------------------------------------------
install_tools() {
    echo "=================================================================="
    echo " Phase 1: Installing Open-Source Security Scanners"
    echo " Target directory: ${TOOLS_DIR}"
    echo "=================================================================="

    # 1a. Gitleaks (MIT License)
    if command -v gitleaks >/dev/null 2>&1; then
        log_ok "Gitleaks already installed: $(gitleaks version)"
    else
        GITLEAKS_VERSION="8.21.2"
        log_info "Installing Gitleaks v${GITLEAKS_VERSION}..."
        curl -sSfL "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_${OS}_${ARCH_GITLEAKS}.tar.gz" \
            | tar -xz -C "${BIN_DIR}" gitleaks
        chmod +x "${BIN_DIR}/gitleaks"
        log_ok "Installed Gitleaks: $(gitleaks version)"
    fi

    # 1b. Hadolint (GPL-3.0 License)
    if command -v hadolint >/dev/null 2>&1; then
        log_ok "Hadolint already installed: $(hadolint --version)"
    else
        HADOLINT_VERSION="2.12.0"
        HADOLINT_OS="$(uname -s)"
        log_info "Installing Hadolint v${HADOLINT_VERSION}..."
        curl -sSfL "https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}/hadolint-${HADOLINT_OS}-${ARCH_HADOLINT}" \
            -o "${BIN_DIR}/hadolint"
        chmod +x "${BIN_DIR}/hadolint"
        log_ok "Installed Hadolint: $(hadolint --version)"
    fi

    # 1c. Trivy (Apache-2.0 License)
    if command -v trivy >/dev/null 2>&1; then
        log_ok "Trivy already installed: $(trivy --version | head -n 1)"
    else
        log_info "Installing Trivy..."
        curl -sfL https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh \
            | sh -s -- -b "${BIN_DIR}"
        log_ok "Installed Trivy: $(trivy --version | head -n 1)"
    fi

    # 1d. Python Tools: Bandit, pip-audit, Flake8 (Apache-2.0 / MIT)
    if [[ ! -d "${VENV_DIR}" ]]; then
        log_info "Creating Python virtual environment at ${VENV_DIR}..."
        python3 -m venv "${VENV_DIR}"
    fi

    if command -v bandit >/dev/null 2>&1 && command -v pip-audit >/dev/null 2>&1 && command -v flake8 >/dev/null 2>&1; then
        log_ok "Bandit, pip-audit, and Flake8 already installed in virtualenv."
    else
        log_info "Installing Bandit, pip-audit, and Flake8 into virtualenv..."
        "${VENV_DIR}/bin/pip" install --quiet --upgrade pip
        if [[ -f "${SERVICE_DIR:-${REPO_DIR}}/requirements.txt" ]]; then
            "${VENV_DIR}/bin/pip" install --quiet bandit pip-audit flake8 -r "${SERVICE_DIR:-${REPO_DIR}}/requirements.txt"
        else
            "${VENV_DIR}/bin/pip" install --quiet bandit pip-audit flake8
        fi
        log_ok "Installed Bandit ($(bandit --version | head -n 1)), pip-audit ($(pip-audit --version)), Flake8 ($(flake8 --version | head -n 1))"
    fi

    # 1e. Expose tools globally on system PATH (/usr/local/bin & ~/.bashrc)
    log_info "Linking security scanners to system PATH (${SYSTEM_BIN_DIR})..."
    local sudo_cmd=""
    if [[ ! -w "${SYSTEM_BIN_DIR}" ]]; then
        if command -v sudo >/dev/null 2>&1; then
            sudo_cmd="sudo"
        fi
    fi

    for tool_bin in "${BIN_DIR}/gitleaks" "${BIN_DIR}/hadolint" "${BIN_DIR}/trivy" \
                    "${VENV_DIR}/bin/bandit" "${VENV_DIR}/bin/pip-audit" "${VENV_DIR}/bin/flake8"; do
        if [[ -x "${tool_bin}" ]]; then
            local tool_name
            tool_name="$(basename "${tool_bin}")"
            if [[ -w "${SYSTEM_BIN_DIR}" ]] || [[ -n "${sudo_cmd}" ]]; then
                ${sudo_cmd} ln -sf "${tool_bin}" "${SYSTEM_BIN_DIR}/${tool_name}" 2>/dev/null || true
            fi
        fi
    done

    local path_export="export PATH=\"${BIN_DIR}:${VENV_DIR}/bin:\$PATH\""
    for rc_file in "${HOME}/.bashrc" "${HOME}/.profile"; do
        if [[ -f "${rc_file}" ]] && ! grep -qF "${BIN_DIR}" "${rc_file}" 2>/dev/null; then
            {
                echo ""
                echo "# Local CI Security & Quality Scanners"
                echo "${path_export}"
            } >> "${rc_file}" 2>/dev/null || true
            log_ok "Added ${BIN_DIR} and ${VENV_DIR}/bin to ${rc_file}"
        fi
    done
    log_ok "Security tools linked to PATH (${BIN_DIR}, ${VENV_DIR}/bin, ${SYSTEM_BIN_DIR})"
    echo ""
}

# ------------------------------------------------------------------------------
# 2. Execution / Scanning Phase & Report Generation
# ------------------------------------------------------------------------------
SUMMARY_ROWS=()
DETAIL_SECTIONS_MD=""
DETAIL_SECTIONS_HTML=""

record_check() {
    local step_name="$1"
    local tool_name="$2"
    local target_name="$3"
    local status="$4"
    local output_file="$5"

    local raw_output=""
    if [[ -f "${output_file}" ]]; then
        # Strip ANSI color codes for clean Markdown/HTML output
        raw_output="$(sed 's/\x1b\[[0-9;]*m//g' "${output_file}")"
    fi

    SUMMARY_ROWS+=("${step_name}|${tool_name}|${target_name}|${status}")

    DETAIL_SECTIONS_MD+="### ${step_name} — \`${target_name}\` (${status})"$'\n\n'
    DETAIL_SECTIONS_MD+="**Tool:** \`${tool_name}\`"$'\n\n'
    if [[ -n "${raw_output}" ]]; then
        DETAIL_SECTIONS_MD+='```text'$'\n'"${raw_output}"$'\n''```'$'\n\n'
    else
        DETAIL_SECTIONS_MD+="_No findings or console output._"$'\n\n'
    fi

    local badge_class="pass"
    [[ "${status}" == "FAIL" ]] && badge_class="fail"
    [[ "${status}" == "WARN" ]] && badge_class="warn"

    local escaped_output
    escaped_output="$(python3 -c 'import html, sys; print(html.escape(sys.stdin.read()))' <<< "${raw_output}")"

    DETAIL_SECTIONS_HTML+="<div class=\"card\">"
    DETAIL_SECTIONS_HTML+="<div class=\"card-header\"><span><strong>${step_name}</strong> &mdash; <code>${target_name}</code> <small>(${tool_name})</small></span><span class=\"badge ${badge_class}\">${status}</span></div>"
    if [[ -n "${escaped_output}" ]]; then
        DETAIL_SECTIONS_HTML+="<pre>${escaped_output}</pre>"
    else
        DETAIL_SECTIONS_HTML+="<p class=\"empty\">No findings or console output.</p>"
    fi
    DETAIL_SECTIONS_HTML+="</div>"$'\n'
}

generate_reports() {
    local failures="$1"
    local timestamp
    timestamp="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    local overall_status="PASSED"
    local overall_class="pass"
    if [[ "${failures}" -gt 0 ]]; then
        overall_status="FAILED (${failures} issue(s))"
        overall_class="fail"
    fi

    # 1. Write Markdown Report
    {
        echo "# CI/CD Security & Quality Scan Report (${TECH_STACK})"
        echo ""
        echo "- **Generated:** ${timestamp}"
        echo "- **Technology Stack:** \`${TECH_STACK}\`"
        echo "- **Repository:** \`${SERVICE_DIR}\`"
        echo "- **Overall Status:** **${overall_status}**"
        echo ""
        echo "## Summary"
        echo ""
        echo "| Check | Tool | Target | Status |"
        echo "| :--- | :--- | :--- | :---: |"
        for row in "${SUMMARY_ROWS[@]}"; do
            IFS='|' read -r c_step c_tool c_target c_status <<< "${row}"
            local icon="PASS"
            [[ "${c_status}" == "FAIL" ]] && icon="FAIL"
            [[ "${c_status}" == "WARN" ]] && icon="WARN"
            echo "| ${c_step} | \`${c_tool}\` | \`${c_target}\` | **${icon}** |"
        done
        echo ""
        echo "## Detailed Scan Output"
        echo ""
        printf "%s" "${DETAIL_SECTIONS_MD}"
    } > "${REPORT_MD}"

    # 2. Write HTML Report
    {
        cat <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Security &amp; Quality Scan Report</title>
  <style>
    :root {
      --bg: #0f172a;
      --surface: #1e293b;
      --border: #334155;
      --text: #f8fafc;
      --muted: #94a3b8;
      --pass: #10b981;
      --fail: #ef4444;
      --warn: #f59e0b;
    }
    body {
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: var(--bg);
      color: var(--text);
      margin: 0;
      padding: 2rem;
      line-height: 1.5;
    }
    .container { max-width: 1100px; margin: 0 auto; }
    header {
      display: flex;
      justify-content: space-between;
      align-items: center;
      border-bottom: 1px solid var(--border);
      padding-bottom: 1rem;
      margin-bottom: 2rem;
    }
    h1, h2 { margin: 0 0 0.75rem 0; }
    .meta { color: var(--muted); font-size: 0.9rem; }
    .badge {
      display: inline-block;
      padding: 0.25rem 0.75rem;
      border-radius: 9999px;
      font-weight: 700;
      font-size: 0.8rem;
      text-transform: uppercase;
    }
    .badge.pass { background: rgba(16, 185, 129, 0.15); color: var(--pass); border: 1px solid var(--pass); }
    .badge.fail { background: rgba(239, 68, 68, 0.15); color: var(--fail); border: 1px solid var(--fail); }
    .badge.warn { background: rgba(245, 158, 11, 0.15); color: var(--warn); border: 1px solid var(--warn); }
    table {
      width: 100%;
      border-collapse: collapse;
      background: var(--surface);
      border-radius: 8px;
      overflow: hidden;
      margin-bottom: 2rem;
      border: 1px solid var(--border);
    }
    th, td {
      padding: 0.75rem 1rem;
      text-align: left;
      border-bottom: 1px solid var(--border);
    }
    th { background: rgba(255, 255, 255, 0.04); color: var(--muted); font-size: 0.85rem; text-transform: uppercase; }
    code {
      background: rgba(255, 255, 255, 0.08);
      padding: 0.15rem 0.4rem;
      border-radius: 4px;
      font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
      font-size: 0.88em;
    }
    .card {
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 8px;
      margin-bottom: 1.25rem;
      overflow: hidden;
    }
    .card-header {
      display: flex;
      justify-content: space-between;
      align-items: center;
      padding: 0.75rem 1rem;
      background: rgba(255, 255, 255, 0.03);
      border-bottom: 1px solid var(--border);
    }
    pre {
      margin: 0;
      padding: 1rem;
      overflow-x: auto;
      font-size: 0.82rem;
      color: #e2e8f0;
      background: #0b1120;
    }
    .empty { padding: 0.75rem 1rem; margin: 0; color: var(--muted); font-style: italic; }
  </style>
</head>
<body>
  <div class="container">
    <header>
      <div>
        <h1>CI/CD Security &amp; Quality Scan Report (${TECH_STACK})</h1>
        <div class="meta">Generated: ${timestamp} &bull; Stack: <code>${TECH_STACK}</code> &bull; Repository: <code>${SERVICE_DIR}</code></div>
      </div>
      <span class="badge ${overall_class}">${overall_status}</span>
    </header>

    <h2>Summary</h2>
    <table>
      <thead>
        <tr>
          <th>Check</th>
          <th>Tool</th>
          <th>Target</th>
          <th>Status</th>
        </tr>
      </thead>
      <tbody>
EOF
        for row in "${SUMMARY_ROWS[@]}"; do
            IFS='|' read -r c_step c_tool c_target c_status <<< "${row}"
            local b_cls="pass"
            [[ "${c_status}" == "FAIL" ]] && b_cls="fail"
            [[ "${c_status}" == "WARN" ]] && b_cls="warn"
            echo "        <tr><td>${c_step}</td><td><code>${c_tool}</code></td><td><code>${c_target}</code></td><td><span class=\"badge ${b_cls}\">${c_status}</span></td></tr>"
        done
        cat <<EOF
      </tbody>
    </table>

    <h2>Detailed Scan Output</h2>
    ${DETAIL_SECTIONS_HTML}
  </div>
</body>
</html>
EOF
    } > "${REPORT_HTML}"
}

run_scans() {
    local failures=0
    local tmp_out
    tmp_out="$(mktemp)"
    trap 'rm -f "${tmp_out}"' RETURN

    local service_dir="${SERVICE_DIR}"
    local service_name="${SERVICE_NAME}"

    echo "=================================================================="
    echo " Phase 2: Running Security & Quality Scans for ${TECH_STACK} (${service_name})"
    echo " Repository directory: ${service_dir}"
    echo "=================================================================="

    # 2a. Gitleaks: Secret Detection
    log_info "[1/5] Running Gitleaks secret detection on ${service_name}..."
    if [[ -d "${service_dir}" ]]; then
        if gitleaks detect --source "${service_dir}" --no-git --exit-code 1 >"${tmp_out}" 2>&1; then
            cat "${tmp_out}"
            log_ok "No hardcoded secrets found in ${service_name}"
            record_check "Secret Detection" "gitleaks" "${service_name}" "PASS" "${tmp_out}"
        else
            cat "${tmp_out}"
            log_err "Secrets detected in ${service_name}!"
            record_check "Secret Detection" "gitleaks" "${service_name}" "FAIL" "${tmp_out}"
            failures=$((failures + 1))
        fi
    fi
    echo ""

    # 2b. Language-Specific Linting, SAST & Dependency Audit (SCA)
    if [[ "${TECH_STACK}" == "python3" ]]; then
        log_info "[2/5] Running Flake8, Bandit SAST & pip-audit on ${service_name}..."
        if flake8 "${service_dir}" --count --select=E9,F63,F7,F82 --show-source --statistics >"${tmp_out}" 2>&1; then
            cat "${tmp_out}"
            log_ok "Flake8 syntax/undefined check passed on ${service_name}"
            record_check "Python Linting" "flake8" "${service_name}" "PASS" "${tmp_out}"
        else
            cat "${tmp_out}"
            log_err "Flake8 reported issues in ${service_name}"
            record_check "Python Linting" "flake8" "${service_name}" "FAIL" "${tmp_out}"
            failures=$((failures + 1))
        fi

        if bandit -r "${service_dir}/main.py" "${service_dir}/migrate.py" -ll -ii >"${tmp_out}" 2>&1; then
            cat "${tmp_out}"
            log_ok "Bandit SAST passed on ${service_name} (no Medium/High issues)"
            record_check "Python SAST" "bandit" "${service_name} (main.py, migrate.py)" "PASS" "${tmp_out}"
        else
            cat "${tmp_out}"
            log_err "Bandit SAST found security issues in ${service_name}"
            record_check "Python SAST" "bandit" "${service_name} (main.py, migrate.py)" "FAIL" "${tmp_out}"
            failures=$((failures + 1))
        fi

        if pip-audit -r "${service_dir}/requirements.txt" >"${tmp_out}" 2>&1; then
            cat "${tmp_out}"
            log_ok "pip-audit passed (no known CVEs in Python dependencies)"
            record_check "Python Dependency Audit (SCA)" "pip-audit" "${service_name}/requirements.txt" "PASS" "${tmp_out}"
        else
            cat "${tmp_out}"
            log_err "pip-audit found vulnerable dependencies in ${service_name}/requirements.txt"
            record_check "Python Dependency Audit (SCA)" "pip-audit" "${service_name}/requirements.txt" "FAIL" "${tmp_out}"
            failures=$((failures + 1))
        fi
    else
        log_info "[2/5] Running Node.js syntax & dependency checks on ${service_name}..."
        if command -v node >/dev/null 2>&1; then
            if (cd "${service_dir}" && node --check server.js) >"${tmp_out}" 2>&1; then
                cat "${tmp_out}"
                log_ok "Node.js syntax check passed on ${service_name}/server.js"
                record_check "Node.js Syntax Check" "node --check" "${service_name}/server.js" "PASS" "${tmp_out}"
            else
                cat "${tmp_out}"
                log_err "Node.js syntax check failed on ${service_name}/server.js"
                record_check "Node.js Syntax Check" "node --check" "${service_name}/server.js" "FAIL" "${tmp_out}"
                failures=$((failures + 1))
            fi
        fi

        if command -v npm >/dev/null 2>&1 && [[ -f "${service_dir}/package-lock.json" ]]; then
            if (cd "${service_dir}" && npm audit --omit=dev --audit-level=high) >"${tmp_out}" 2>&1; then
                cat "${tmp_out}"
                log_ok "npm audit passed on ${service_name}"
                record_check "Node.js Dependency Audit (SCA)" "npm audit" "${service_name}/package.json" "PASS" "${tmp_out}"
            else
                cat "${tmp_out}"
                log_err "npm audit found High/Critical vulnerabilities in ${service_name}"
                record_check "Node.js Dependency Audit (SCA)" "npm audit" "${service_name}/package.json" "FAIL" "${tmp_out}"
                failures=$((failures + 1))
            fi
        fi
    fi
    echo ""

    # 2c. Hadolint: Containerfile Linting (only if container-config exists)
    log_info "[3/5] Running Hadolint on ${TECH_STACK} Containerfile..."
    local containerfile_path="${service_dir}/container-config/${TECH_STACK}/Containerfile"
    if [[ -d "${service_dir}/container-config" && -f "${containerfile_path}" ]]; then
        local rel_df="${containerfile_path#"${service_dir}/"}"
        echo "  -> Linting ${rel_df}..."
        if hadolint --failure-threshold warning "${containerfile_path}" >"${tmp_out}" 2>&1; then
            cat "${tmp_out}"
            log_ok "Hadolint passed: ${rel_df}"
            record_check "Containerfile Lint" "hadolint" "${rel_df}" "PASS" "${tmp_out}"
        else
            cat "${tmp_out}"
            log_warn "Hadolint reported warnings/errors in ${rel_df}"
            record_check "Containerfile Lint" "hadolint" "${rel_df}" "FAIL" "${tmp_out}"
            failures=$((failures + 1))
        fi
    else
        log_warn "Skipping Hadolint: ${service_name}/container-config/${TECH_STACK}/Containerfile does not exist."
    fi
    echo ""

    # 2d. Trivy: Filesystem & IaC Scan
    log_info "[4/5] Running Trivy filesystem & IaC scan on ${service_name}..."
    if trivy fs --scanners vuln,secret,misconfig --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 "${service_dir}" >"${tmp_out}" 2>&1; then
        cat "${tmp_out}"
        log_ok "Trivy passed: ${service_name}"
        record_check "Filesystem & IaC Scan" "trivy fs" "${service_name}" "PASS" "${tmp_out}"
    else
        cat "${tmp_out}"
        log_err "Trivy found High/Critical findings in ${service_name}"
        record_check "Filesystem & IaC Scan" "trivy fs" "${service_name}" "FAIL" "${tmp_out}"
        failures=$((failures + 1))
    fi
    echo ""

    # 2e. Unit Tests & Optional Container Image Build/Scan
    log_info "[5/5] Running Unit Tests for ${service_name}..."
    if [[ "${TECH_STACK}" == "python3" ]]; then
        if (cd "${service_dir}" && python3 -m unittest discover -s .) >"${tmp_out}" 2>&1; then
            cat "${tmp_out}"
            log_ok "Backend unit tests passed"
            record_check "Unit Tests" "unittest" "${service_name}" "PASS" "${tmp_out}"
        else
            cat "${tmp_out}"
            log_err "Backend unit tests failed"
            record_check "Unit Tests" "unittest" "${service_name}" "FAIL" "${tmp_out}"
            failures=$((failures + 1))
        fi
    else
        if command -v npm >/dev/null 2>&1; then
            if (cd "${service_dir}" && npm test) >"${tmp_out}" 2>&1; then
                cat "${tmp_out}"
                log_ok "Frontend unit tests passed"
                record_check "Unit Tests" "npm test" "${service_name}" "PASS" "${tmp_out}"
            else
                cat "${tmp_out}"
                log_err "Frontend unit tests failed"
                record_check "Unit Tests" "npm test" "${service_name}" "FAIL" "${tmp_out}"
                failures=$((failures + 1))
            fi
        else
            log_warn "npm not installed locally; skipping frontend unit tests."
        fi
    fi

    if [[ "${BUILD_AND_SCAN_IMAGES}" == "true" ]]; then
        echo ""
        log_info "[Optional] Building and scanning ${service_name} container image (${TECH_STACK})..."
        if [[ -d "${service_dir}/container-config" && -f "${containerfile_path}" ]]; then
            echo "  -> Building ${service_name}:local-scan from ${containerfile_path}..."
            if DOCKER_BUILDKIT=1 docker build \
                --build-arg ARTIFACTORY_HOST="" \
                -t "${service_name}:local-scan" \
                -f "${containerfile_path}" \
                "${service_dir}"; then
                if trivy image --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 "${service_name}:local-scan" >"${tmp_out}" 2>&1; then
                    cat "${tmp_out}"
                    log_ok "Trivy image scan passed: ${service_name}:local-scan"
                    record_check "Container Image Scan" "trivy image" "${service_name}:local-scan" "PASS" "${tmp_out}"
                else
                    cat "${tmp_out}"
                    log_err "Trivy image scan found High/Critical CVEs in ${service_name}:local-scan"
                    record_check "Container Image Scan" "trivy image" "${service_name}:local-scan" "FAIL" "${tmp_out}"
                    failures=$((failures + 1))
                fi
            else
                log_err "Failed to build ${service_name}:local-scan"
                echo "Docker build failed for ${service_name}:local-scan" >"${tmp_out}"
                record_check "Container Image Build" "docker build" "${service_name}:local-scan" "FAIL" "${tmp_out}"
                failures=$((failures + 1))
            fi
        else
            log_warn "Skipping Docker container build: ${service_name}/container-config directory does not exist."
        fi
    fi

    generate_reports "${failures}"

    echo ""
    echo "=================================================================="
    log_info "Reports generated for ${TECH_STACK}:"
    echo "  - Markdown: ${REPORT_MD}"
    echo "  - HTML:     ${REPORT_HTML}"
    if [[ "${failures}" -eq 0 ]]; then
        log_ok "All ${TECH_STACK} security and quality scans passed with 0 failures!"
    else
        log_err "${failures} scan check(s) reported issues. Review output above or open ${REPORT_HTML}."
        exit 1
    fi
    echo "=================================================================="
}

if [[ "${SCAN_ONLY}" == "false" ]]; then
    install_tools
fi

if [[ "${INSTALL_ONLY}" == "false" ]]; then
    run_scans
fi

