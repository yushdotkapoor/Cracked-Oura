"""
Every own-score constant (SCORE_VERSION). Each comment gives its status: a literature key whose number was seen in
the source ("confirmed"), "design choice", or "design choice, unconfirmed" for one that echoes a number seen only
second-hand. Oura's data never sets a constant here; it only checks them.
"""

from datetime import timedelta

SCORE_VERSION = "own-3"
ERAS = ("oura", "ring")

# --- Baselines ---
BASELINE_MIN_VALUES = 7          # as insights/constants.py BASELINE_MIN_VALUES; fewer: no baseline
BASELINE_SETTLED_VALUES = 14     # design choice: below this a contributor is "calibrating"
MAD_SCALE = 1.4826               # 1.4826 x MAD estimates the SD of a normal sample (as insights/constants.py MAD_TO_SD)
BASELINE_DAYS = 60               # design choice: D-60 ... D-1
HRV_ERA_SPLIT = False            # night.average_hrv is not era-split until [M 14] shows a level change

# --- Curves ---
BAND_TOP_D = 0.5                 # band(): 100 at d >= +0.5 (shape: design choice after [L-BUCHHEIT14])
BAND_KNEE_D = -0.5               # 80 at d = -0.5
BAND_KNEE_SCORE = 80
BAND_SLOPE_PER_SD = 30           # then 30 points per SD, so 0 at d = -0.5 - 80/30 = -19/6

# --- Sleep/wake candidates (3.3) ---
CANDIDATES = ("items-motion-1", "own-sw-1")
DEFAULT_CANDIDATE = "items-motion-1"  # design: a TST rho difference below 0.02 goes to items-motion-1
SLOT_S = 30
MINUTE_SLOTS = 2
# shortcut: one 0x47 per 30-s slot is assumed (design check 6, the 0x47:0x46 ratio 1.33). If the owner's WP-OS0
# count does not close that flag, a coverage rule replaces this plain share in sleepwake.coverage_ok.
COVERAGE_MIN = 0.8               # as derive.MOTION_COVERAGE_MIN; known slots / window slots
EPOCH_SLOTS = 10                 # candidate A: 5-min epochs
EPOCH_MIN_KNOWN = 5              # design choice: an epoch with fewer known slots is unknown
EPOCH_AWAKE_M = 4                # design choice: awake when moving x 10 / known >= 4
B_BEFORE, B_AFTER = 4, 2         # design choice: candidate B's window j-4 ... j+2 (Cole-Kripke/Sadeh form)
B_WINDOW = B_BEFORE + 1 + B_AFTER
B_MIN_KNOWN = 4                  # design choice: fewer known minutes in the window -> unknown
B_WAKE_S = 3                     # design choice: wake candidate at S >= 3
RESCORE_RULES = ((10, 3), (4, 1))  # design choice, unconfirmed [L-WEBSTER-RULES]: after >= 10 wake -> 3, >= 4 -> 1
HR_RULE_BPM = 10                 # design choice [L-STEIN][L-TRINDER]: HR >= night median + 10
HR_RULE_MIN_VALUES = 6           # design choice: below 6 HR values the HR rule is off and RHR, HRV are null (6.6)
HR_WINDOW = timedelta(minutes=5)
RING_HR_STAMP = "end"            # [M 12] default: a ring value stamped ts covers [ts - 5 min, ts); Oura: [ts, ts + 5)
ONSET_SLEEP_MINUTES = 10         # design choice: onset = the first run of 10 sleep minutes
AWAKENING_MIN_MINUTES = 6        # "> 5 minutes" [L-NSF17], confirmed (abstract)
HYPNOGRAM_AWAKE = 4              # Oura's sleep_phase code for awake (data_api.STAGES)
AWAKENING_30S_SLOTS = 11         # design choice: > 5 min of awake 30-s phases
AWAKENING_5MIN_EPOCHS = 2        # design choice: >= 2 awake 5-min phases

# --- Sleep (3.5): (x, score) knots, weights ---
TOTAL_SLEEP_KNOTS = ((4, 0), (5, 100 / 3), (6, 200 / 3), (7, 100), (9, 100), (10, 85), (11, 60), (12, 40))
# hours: 5/6/7 PSQI band values [L-PSQI]; 7-9 h [L-NSF15], confirmed; 4 h and above 9 h: design choices
EFFICIENCY_KNOTS = ((55, 0), (65, 100 / 3), (75, 200 / 3), (85, 100))
# %: 65/75/85 PSQI; 85 [L-NSF17] confirmed by the check; 55 -> 0 design choice
LATENCY_KNOTS = ((30, 100), (60, 100 / 3), (90, 0))
# minutes: 30/60 PSQI and [L-NSF17] confirmed by the check; 33 1/3 and 90 -> 0 design choices
WASO_KNOTS = ((20, 100), (41, 0))           # minutes [L-NSF17], confirmed by the check
AWAKENINGS_KNOTS = ((1, 100), (4, 0))        # count [L-NSF17], confirmed by the check
MIDPOINT_ORIGIN_MIN = 1080                   # the m scale starts at 18:00
MIDPOINT_KNOTS = ((360, 0), (480, 100), (600, 100), (720, 0))
# m: 480/600 = 02:00-04:00 [L-SH-CUT] confirmed by the check; 360/720 design choices
REGULARITY_DAYS = 14                         # design choice
REGULARITY_MIN_NIGHTS = 7                    # design choice
REGULARITY_KNOTS = ((30, 100), (120, 0))     # design choices (30 echoes [L-SH-CUT]'s "SD < 30 min")
SLEEP_WEIGHTS = {"total_sleep": 2, "efficiency": 1, "latency": 1, "restfulness": 1, "timing": 1}
SLEEP_MIN_OTHERS = 2                         # design choice: total_sleep and at least two others

# --- Readiness (3.7) ---
RHR_FLOOR_BPM = 1.0                          # design choice
HRV_SHORT_DAYS = 7                           # 7-day rolling ln rMSSD [L-PLEWS12], confirmed
HRV_SHORT_MIN = 5                            # design choice: 5 of 7
HRV_LONG_FIRST, HRV_LONG_LAST = 66, 7        # design choice: D-66 ... D-7, no overlap with the short mean
HRV_FLOOR = 0.05                             # design choice (ln units)
TEMP_FLOOR_C = 0.1                           # design choice, under the 0.30 C of [L-MAIJALA19]
TEMP_DEVIATION_DAYS = 28                     # as raw_metrics.TEMP_BASELINE_DAYS
TEMP_DEVIATION_MIN = 7                       # as raw_metrics.TEMP_BASELINE_MIN
MIN_SKIN_TEMP = 30.0                         # as raw_metrics.MIN_SKIN_TEMP
MIN_TEMP_READINGS = 30                       # as raw_metrics.MIN_TEMP_READINGS
# 0.95 is inherited from raw_metrics, where it was checked against Oura's own temperature deviation on real data
# (the warm plateau tracks it far better than the median or mean); the design adopts it as is (3.7), not refitted.
SKIN_TEMP_QUANTILE = 0.95                    # as raw_metrics.SKIN_TEMP_QUANTILE
EARLY_HRV_START = timedelta(minutes=30)      # [L-PIETILA], confirmed (full text)
EARLY_HRV_END = timedelta(minutes=210)       # 30 min + 3 h [L-PIETILA]
EARLY_HRV_MIN_WINDOWS = 24                   # design choice: 24 of 36
SLEEP_BALANCE_DAYS = 14                      # design choice
SLEEP_BALANCE_MIN_NIGHTS = 10                # design choice
SLEEP_NEED_S = 7 * 3600                      # 7 h, the lower end of 7-9 h [L-NSF15]
SLEEP_BALANCE_KNOTS = ((3.5, 100), (7, 60), (14, 0))  # debt hours; design choices [L-VANDONGEN]
RECOVERY_INDEX_KNOTS = ((0, 0), (6, 100))
# elapsed hours from the lowest HR to the final wake: 6 h from Oura's public description of its Recovery Index
# contributor ("six hours of sleep, or more, after your heart rate reaches its lowest point"); 0 h and elapsed time
# instead of sleep time: design choices
# early_hrv 0 since own-2: one night's HRV is noisy next to the smallest important change [L-PLEWS12],
# [L-BUCHHEIT14]. own-3 adds recovery_index (pre-registered).
READINESS_WEIGHTS = {"resting_heart_rate": 1, "hrv_balance": 1, "body_temperature": 1, "early_hrv": 0,
                     "recovery_index": 1, "sleep_balance": 1, "previous_night": 1}
READINESS_REQUIRED = ("resting_heart_rate", "hrv_balance")

# --- Activity (3.8; amendment 2026-12-18 b): contributors 1-3 only, equal weights ---
ACTIVITY_VALID_WORN_MIN = 600                # [L-WEARTIME]: a valid day has >= 600 worn waking minutes
ACTIVITY_ELIGIBLE_WORN_MIN = 45              # design choice: an eligible hour has >= 45 worn waking minutes
ACTIVITY_MOVED_RUN_MIN = 2                   # [L-DUNSTAN12]: a run of >= 2 consecutive active minutes
ACTIVITY_MET_ACTIVE = 1.5                    # Oura era: active = MET > 1.5, not sedentary [L-SBRN17], confirmed
ACTIVITY_SEDENTARY_FLOOR_H = 1.0             # design choice: stay_active's spread floor, 1 h
MEET_TARGETS_KNOTS = ((0.5, 0), (1.0, 100))  # q = active min / median60; design choices
MOVE_EVERY_HOUR_KNOTS = ((0.5, 0), (1.0, 100))  # moved / eligible hours; design choices
ACTIVITY_WEIGHTS = {"stay_active": 1, "move_every_hour": 1, "meet_daily_targets": 1}
ACTIVITY_REQUIRED = ("stay_active", "meet_daily_targets")  # design choice: both need >= 7 valid earlier days
# Activity has its own version, so it never relabels the sleep and readiness scores (SCORE_VERSION).
ACTIVITY_VERSION = "own-activity-1"
