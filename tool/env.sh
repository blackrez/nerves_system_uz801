# SPDX-FileCopyrightText: 2026 Nabil Servais
#
# SPDX-License-Identifier: Apache-2.0

# Source this before running mix, so Nerves' Apple-container build runner
# finds the workaround wrapper in tool/ first.
#
#   source tool/env.sh
#
_uz801_tool_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PATH="$_uz801_tool_dir:$PATH"
unset _uz801_tool_dir
