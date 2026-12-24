# May our own calories and workouts be shown?

The ring sends one activity value (a MET) a minute. The Server turns these into active calories, total calories and
detected workouts of its own (`backend/src/energy.py`). They are estimates, not Oura's numbers, and no score reads
them. They stay hidden until this check has passed and you show them.

## Run it

On the Server, as your own user, in the folder `~/Oura`. First store your profile. Replace the four values; sex
picks which of the two constants of the resting-energy formula is used. The profile is kept in the settings file of the
data folder on the Server (`oura_config.json`, readable by you only), and so also in its backups. No command prints it
and nothing logs it; only your shell's history keeps the line you typed.

```
backend/venv/bin/python -m backend.src.cli energy set-profile --weight-kg 70 --height-cm 175 --birth-year 1990 --sex male
```

Then run the check. It only reads, and prints no day, time, serial or profile value, so its output can be sent as it is.

```
backend/venv/bin/python -m backend.src.devtools.energy_check
```

The last three lines are the verdicts. Show only what says `pass`:

```
backend/venv/bin/python -m backend.src.cli energy show active_calories total_calories workouts
```

`energy hide workouts` hides a part again, `energy status` says what is shown, and `energy clear-profile` forgets the
profile. Each applies at once. Without a profile there are no calories; workouts need none.

- `fail`: do not show that part. Send the output.
- `insufficient`: too little data, or no profile. For the ring's part, run it again after more days.
- An `error` line with `DatabaseChanged`: an upload came in during the run. Run it again.

## The formulas

- **Resting energy**, kcal a day: 10 x kg + 6.25 x cm - 5 x age, + 5 (male) or - 161 (female). Mifflin et al. 1990,
  Am J Clin Nutr 51:241-247, [doi 10.1093/ajcn/51.2.241](https://doi.org/10.1093/ajcn/51.2.241).
- **One MET** is 1 kcal per kg and hour, so a minute at M MET costs (M - 1) x kg / 60 kcal above rest. Ainsworth et
  al. 2011, [doi 10.1249/MSS.0b013e31821ece12](https://doi.org/10.1249/MSS.0b013e31821ece12).
- **Active calories** add that up over the minutes at 1.5 MET or more, the upper edge of sedentary behaviour (Tremblay
  et al. 2017, [doi 10.1186/s12966-017-0525-8](https://doi.org/10.1186/s12966-017-0525-8)) and the one Oura's
  [help page](https://support.ouraring.com/hc/en-us/articles/360025576833) names.
- **Total calories** are a whole day's resting energy plus that cost over every minute above 1 MET. The day must be over.
- **A workout** is 10 minutes or more at 3 MET or more, interrupted by at most 2 minutes at a time (Troiano et al. 2008,
  [doi 10.1249/mss.0b013e31815a51b3](https://doi.org/10.1249/mss.0b013e31815a51b3)), with a mean of 3 MET or more. Its
  heart rate is the mean of the ring's own 5-minute values. The type of activity is not guessed.
- A day needs 600 minutes with a value.

## The limits, fixed before any result was seen (energy-check-1)

If a limit or a formula is changed after a run, that run no longer counts: the check gets a new version, and what was
changed is judged on days that were not looked at.

**Oura-era days.** Our formulas run on Oura's own minute values and are compared with Oura's results, so only the
formulas are tested, not the ring's records.

| Limit | Value | Why |
|---|---|---|
| `ERA_DAYS` | 365 | The newest days only: the profile holds today's weight, and an older one was different. |
| `MIN_ERA_DAYS` | 30 | Under a month, one unusual week decides the result. |
| `ACTIVE_MIN_R` | 0.9 | Both sides start from the same minutes, so the days must rank almost alike. A lower r means another formula. |
| `ACTIVE_MAX_BIAS_PCT` | 15 | Active calories scale with weight: a weight 10 % off gives 10 %; 5 % is left for the formula. |
| `ACTIVE_MAX_MEDIAN_ERROR_PCT` | 20 | The bias limit plus 5 % for the scatter from day to day. |
| `TOTAL_MAX_BIAS_PCT` | 10 | Resting energy is most of the total, and the Mifflin formula is within 10 % of a measurement for [most adults](https://pubmed.ncbi.nlm.nih.gov/23631843/). |
| `TOTAL_MAX_MEDIAN_ERROR_PCT` | 10 | The same. There is no limit on r: the total hardly varies, and what varies is the active part. |
| `MIN_WORKOUTS` | 20 | Of Oura's and of ours. Below 20, one workout moves a share by more than 5 points. |
| `WORKOUT_OVERLAP` | 0.5 | Half of Oura's workout inside our bouts counts as found: the two may start at different minutes. |
| `MIN_FOUND_PCT` | 70 | Yoga or weights stay below 3 MET and cannot be found this way; most walks, runs and rides must be. |
| `MIN_CONFIRMED_PCT` | 50 | At least half of what we would show is a workout to Oura too. Brisk walks Oura leaves out are the rest. |

**Ring days.** The ring's own records. All four gates count for each verdict.

| Limit | Value | Why |
|---|---|---|
| `MIN_REST_MINUTES` | 300 | Five hours, less than one night. |
| `REST_MET` | 0.9 to 1.1 | Rest is 1 MET by definition. The byte's scale is known from an older ring only; this is its test on this one. |
| `MIN_RING_DAYS` | 5 | Whole days. The first and the last day are cut off and left out. |
| `MIN_COVERED` | 600 | The minutes a day needs. If the median day has fewer, most days would show nothing. |
| `MAX_REPEATED_PCT` | 10 | Values for a minute that has one. Rounding gives a few; more means that a byte is not one minute. |
| `TIMING_DAYS` | 28 | The newest days, enough minutes and quick to compute. |
| `MAX_SHIFT` | 15 | A record holds at most 13 minutes on a Ring 4; a time taken at the wrong end shows within 15. |
| `MIN_TIMING_MINUTES` | 2000 | Under two days of minutes the correlations below are too loose to compare. |
| `MIN_TIMING_R` | 0.3 | Two measures of one movement must agree at least moderately, else the best shift means nothing. |
| `MAX_BEST_SHIFT` | 1 | Record times are interpolated, and the 30 s a motion record covers may lie before or after its time. |
| `MIN_ORDER_MARGIN` | 0.02 | About twice the error of a correlation over 10,000 minutes. Not used when each record holds one value. |

## Reading the timing lines

No source proves on a Ring 5 which minute each value of a record belongs to. The Server takes the last value as the
minute that ends at the record's time. The check compares that (`last_is_newest`) and the reverse order
(`first_is_newest`) with the ring's motion records, moved by -15 to +15 minutes. `r_by_shift` lists the 31 correlations
from -15 to +15.

| Result | Meaning |
|---|---|
| `last_is_newest` best, shift -1 to 1 | As the Server does it. |
| `last_is_newest` best, shift +L | Our minutes are L minutes too early. About a record's length: the time is the record's first minute. |
| `last_is_newest` best, shift -L | Our minutes are L minutes too late. |
| `first_is_newest` best | The values run the other way. |

Order and time are in one function, `met_minutes` in `backend/src/ring/derive.py`.

## Accuracy

Not known for this ring. The minute values themselves cannot be checked at home beyond rest and timing, so shown numbers
are estimates even after a `pass`. Heavy lifting, cycling and swimming move the hand little and are likely to be too low.
