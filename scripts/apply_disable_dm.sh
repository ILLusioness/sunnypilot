#!/usr/bin/env bash
# Surgical patch: add DisableDriverMonitoring to the active sunnypilot tree.
# Usage on device: bash /data/openpilot/scripts/apply_disable_dm.sh
# Or: curl -fsSL ... | bash  (after this script is on the branch)
set -euo pipefail

ROOT="$(readlink -f "${1:-/data/openpilot}")"
cd "$ROOT"

PARAMS_H=""
PROCESS_CFG=""
DMON_PY=""
MICI_TOGGLES=""
TICI_TOGGLES=""

for base in "" "openpilot/"; do
  [ -z "$PARAMS_H" ] && [ -f "${base}common/params_keys.h" ] && PARAMS_H="${base}common/params_keys.h"
  [ -z "$PROCESS_CFG" ] && [ -f "${base}system/manager/process_config.py" ] && PROCESS_CFG="${base}system/manager/process_config.py"
  [ -z "$DMON_PY" ] && [ -f "${base}selfdrive/monitoring/dmonitoringd.py" ] && DMON_PY="${base}selfdrive/monitoring/dmonitoringd.py"
  [ -z "$MICI_TOGGLES" ] && [ -f "${base}selfdrive/ui/mici/layouts/settings/toggles.py" ] && MICI_TOGGLES="${base}selfdrive/ui/mici/layouts/settings/toggles.py"
  [ -z "$TICI_TOGGLES" ] && [ -f "${base}selfdrive/ui/layouts/settings/toggles.py" ] && TICI_TOGGLES="${base}selfdrive/ui/layouts/settings/toggles.py"
done

echo "ROOT=$ROOT"
echo "PARAMS_H=$PARAMS_H"
echo "PROCESS_CFG=$PROCESS_CFG"
echo "DMON_PY=$DMON_PY"
echo "MICI_TOGGLES=$MICI_TOGGLES"
echo "TICI_TOGGLES=$TICI_TOGGLES"

python3 - "$PARAMS_H" "$PROCESS_CFG" "$DMON_PY" "$MICI_TOGGLES" "$TICI_TOGGLES" <<'PY'
import pathlib, sys, re

params_h, process_cfg, dmon_py, mici, tici = sys.argv[1:]

def read(p):
  return pathlib.Path(p).read_text(encoding="utf-8") if p else ""

def write(p, text):
  pathlib.Path(p).write_text(text, encoding="utf-8")
  print("wrote", p)

# --- params_keys.h ---
if params_h:
  t = read(params_h)
  if "DisableDriverMonitoring" not in t:
    needle = '{"AlwaysOnDM", {PERSISTENT | BACKUP, BOOL}},'
    insert = needle + '\n    {"DisableDriverMonitoring", {PERSISTENT | BACKUP, BOOL, "0"}},'
    if needle not in t:
      raise SystemExit(f"AlwaysOnDM entry not found in {params_h}")
    t = t.replace(needle, insert, 1)
    write(params_h, t)
  else:
    print("params already patched")

# --- process_config.py ---
if process_cfg:
  t = read(process_cfg)
  if "DisableDriverMonitoring" not in t:
    drv = '''def driverview(started: bool, params: Params, CP: car.CarParams) -> bool:
  return started or params.get_bool("IsDriverViewEnabled")
'''
    extra = '''def driverview(started: bool, params: Params, CP: car.CarParams) -> bool:
  return started or params.get_bool("IsDriverViewEnabled")

def driver_monitoring_model(started: bool, params: Params, CP: car.CarParams) -> bool:
  return driverview(started, params, CP) and not params.get_bool("DisableDriverMonitoring")

def driver_monitoring_policy(started: bool, params: Params, CP: car.CarParams) -> bool:
  if params.get_bool("DisableDriverMonitoring"):
    return started
  return driverview(started, params, CP)
'''
    if drv not in t:
      raise SystemExit(f"driverview block not found in {process_cfg}")
    t = t.replace(drv, extra, 1)
    t = t.replace(
      'PythonProcess("dmonitoringmodeld", "selfdrive.modeld.dmonitoringmodeld", driverview,',
      'PythonProcess("dmonitoringmodeld", "selfdrive.modeld.dmonitoringmodeld", driver_monitoring_model,',
      1,
    )
    # newer trees nest under openpilot.selfdrive...
    t = t.replace(
      'PythonProcess("dmonitoringmodeld", "openpilot.selfdrive.modeld.dmonitoringmodeld", driverview,',
      'PythonProcess("dmonitoringmodeld", "openpilot.selfdrive.modeld.dmonitoringmodeld", driver_monitoring_model,',
      1,
    )
    t = t.replace(
      'PythonProcess("dmonitoringd", "selfdrive.monitoring.dmonitoringd", driverview,',
      'PythonProcess("dmonitoringd", "selfdrive.monitoring.dmonitoringd", driver_monitoring_policy,',
      1,
    )
    t = t.replace(
      'PythonProcess("dmonitoringd", "openpilot.selfdrive.monitoring.dmonitoringd", driverview,',
      'PythonProcess("dmonitoringd", "openpilot.selfdrive.monitoring.dmonitoringd", driver_monitoring_policy,',
      1,
    )
    write(process_cfg, t)
  else:
    print("process_config already patched")

# --- dmonitoringd.py ---
if dmon_py:
  t = read(dmon_py)
  if "DisableDriverMonitoring" not in t:
    if "import time" not in t:
      t = t.replace("#!/usr/bin/env python3\n", "#!/usr/bin/env python3\nimport time\n", 1)
    if "from cereal import log" not in t and "from openpilot.cereal" not in t:
      # keep messaging import style; add log import next to messaging
      t = re.sub(
        r"(import (?:openpilot\.)?cereal\.messaging as messaging\n)",
        r"\1from cereal import log\n",
        t,
        count=1,
      )
      if "from cereal import log" not in t:
        t = re.sub(
          r"(import openpilot\.cereal\.messaging as messaging\n)",
          r"\1from openpilot.cereal import log\n",
          t,
          count=1,
        )

    helper = '''
AlertLevel = log.DriverMonitoringState.AlertLevel
MonitoringPolicy = log.DriverMonitoringState.MonitoringPolicy


def disabled_monitoring_packet():
  dat = messaging.new_message('driverMonitoringState', valid=True)
  dm = dat.driverMonitoringState
  dm.lockout = False
  dm.alertCountLockoutPercent = 0
  dm.alertTimeLockoutPercent = 0
  dm.alwaysOn = False
  dm.alwaysOnLockout = False
  dm.alertLevel = AlertLevel.none
  dm.activePolicy = MonitoringPolicy.wheeltouch
  dm.visionPolicyState.awarenessPercent = 100
  dm.visionPolicyState.faceDetected = True
  dm.visionPolicyState.isDistracted = False
  dm.visionPolicyState.uncertainOffroadAlertPercent = 0
  dm.wheeltouchPolicyState.awarenessPercent = 100
  dm.wheeltouchPolicyState.driverInteracting = True
  return dat

'''
    t = t.replace(
      "from openpilot.selfdrive.monitoring.policy import DriverMonitoring\n\n",
      "from openpilot.selfdrive.monitoring.policy import DriverMonitoring\n" + helper,
      1,
    )
    # inject disabled short-circuit at start of loop body
    old_loop = "  while True:\n    sm.update()"
    new_loop = """  while True:
    disabled = params.get_bool("DisableDriverMonitoring")
    if disabled:
      pm.send('driverMonitoringState', disabled_monitoring_packet())
      time.sleep(0.05)
      continue

    sm.update()"""
    if old_loop not in t:
      raise SystemExit(f"main loop not found in {dmon_py}")
    t = t.replace(old_loop, new_loop, 1)
    write(dmon_py, t)
  else:
    print("dmonitoringd already patched")

# --- mici toggles ---
if mici:
  t = read(mici)
  if "DisableDriverMonitoring" not in t:
    t = t.replace(
      'always_on_dm_toggle = BigParamControl("always-on driver monitor", "AlwaysOnDM")\n',
      'always_on_dm_toggle = BigParamControl("always-on driver monitor", "AlwaysOnDM")\n'
      '    disable_dm_toggle = BigParamControl("disable driver monitoring", "DisableDriverMonitoring",\n'
      '                                        toggle_callback=restart_needed_callback)\n',
      1,
    )
    t = t.replace(
      "      always_on_dm_toggle,\n",
      "      always_on_dm_toggle,\n      disable_dm_toggle,\n",
      1,
    )
    t = t.replace(
      '      ("AlwaysOnDM", always_on_dm_toggle),\n',
      '      ("AlwaysOnDM", always_on_dm_toggle),\n'
      '      ("DisableDriverMonitoring", disable_dm_toggle),\n',
      1,
    )
    write(mici, t)
  else:
    print("mici toggles already patched")

# --- tici toggles ---
if tici:
  t = read(tici)
  if "DisableDriverMonitoring" not in t:
    t = t.replace(
      '  "AlwaysOnDM": tr_noop("Enable driver monitoring even when sunnypilot is not engaged."),\n',
      '  "AlwaysOnDM": tr_noop("Enable driver monitoring even when sunnypilot is not engaged."),\n'
      '  "DisableDriverMonitoring": tr_noop("Turn off driver monitoring completely. Distraction alerts will not disengage sunnypilot."),\n',
      1,
    )
    t = t.replace(
      '''      "AlwaysOnDM": (
        lambda: tr("Always-On Driver Monitoring"),
        DESCRIPTIONS["AlwaysOnDM"],
        "monitoring.png",
        False,
      ),
''',
      '''      "AlwaysOnDM": (
        lambda: tr("Always-On Driver Monitoring"),
        DESCRIPTIONS["AlwaysOnDM"],
        "monitoring.png",
        False,
      ),
      "DisableDriverMonitoring": (
        lambda: tr("Disable Driver Monitoring"),
        DESCRIPTIONS["DisableDriverMonitoring"],
        "monitoring.png",
        True,
      ),
''',
      1,
    )
    write(tici, t)
  else:
    print("tici toggles already patched")

print("OK")
PY

echo
echo "Patch applied. Reboot to rebuild:"
echo "  sudo reboot"
