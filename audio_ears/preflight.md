# Preflight-Checkliste — VOR jedem Full Suite Run

Jeder Punkt muss mit Command + Output belegt sein. "Code gelesen" ist KEINE Evidence.
Wenn EIN Punkt FAIL ist → KEIN Full Run.

## 1. Analyzer-Klassen

```bash
python3 -c "from audio_ears.suites.analyzers import ANALYZER_MAP; print(f'{len(ANALYZER_MAP)} Analyzer-Klassen'); assert len(ANALYZER_MAP) >= 30"
```
**Erwartung:** ≥30 Analyzer-Klassen, kein ImportError

## 2. INT-Score Regression

```bash
python3 -m audio_ears --test "dispatch_SVF,slope_Ladder,selfosc_SVF" --path internal 2>&1 | grep "INT="
```
**Erwartung:** dispatch_SVF=8, slope_Ladder=9, selfosc_SVF=8 (identisch zu vorher)

## 3. UR22-Score UNTERSCHEIDET sich von INT

```bash
python3 -m audio_ears --test "dispatch_SVF,slope_Ladder" --path all 2>&1 | grep "INT="
```
**Erwartung:** Mindestens 1 Test hat INT≠UR22 (z.B. INT=8 UR22=7)

## 4. UI-Score aus SEPARATEM Run

```bash
ls -la quality_results/wav/dispatch_SVF.f32raw quality_results/wav/ui_dispatch_SVF.f32raw 2>&1
```
**Erwartung:** Beide Dateien existieren, unterschiedliche Größe/Timestamp

## 5. JSON enthält 3 Scores + 3 Details

```bash
python3 -c "
import json
with open('quality_results/filters_summary.json') as f:
    t = json.load(f)['tests'][0]
for k in ['internal_score','internal_detail','ur22_score','ur22_detail','ui_score','ui_detail']:
    print(f'{k}: {t.get(k)}')"
```
**Erwartung:** Alle 6 Felder haben Werte (nicht None, nicht leer)

## 6. HTML zeigt 3 Zeilen pro Test

```bash
grep -c "INT:" quality_results/filters_report.html
grep -c "UR22:" quality_results/filters_report.html
grep -c "UI:" quality_results/filters_report.html
```
**Erwartung:** Alle 3 Zahlen = 173 (jeder atomare Test)

## 7. HTML Messwerte sichtbar

```bash
python3 -c "
import re
with open('quality_results/filters_report.html') as f:
    html = f.read()
idx = html.find('score_dispatch_SVF')
chunk = html[idx:idx+600]
for line in ['INT:', 'UR22:', 'UI:']:
    m = re.search(f'{line}.*?(?=<)', chunk)
    if m: print(m.group(0)[:80])"
```
**Erwartung:** Jede Zeile zeigt Score + Messwerte (z.B. "INT: 8/10 RMS=-11.9dB max_corr=0.60")

## 8. Smoke-Test Assert besteht

```bash
python3 -c "
from audio_ears.suites.filters_v2 import run_filter_suite
# Wenn Smoke-Asserts am Ende von run_filter_suite existieren:
import inspect
src = inspect.getsource(run_filter_suite)
assert 'assert' in src.lower() or 'AssertionError' in src, 'Smoke asserts missing!'
print('Smoke asserts found in run_filter_suite')"
```
**Erwartung:** "Smoke asserts found"

## 9. Kein Score-Kopieren mehr

```bash
grep -n "ur22_score.*objective_score\|objective_score.*ur22_score" audio_ears/suites/filters_v2.py
```
**Erwartung:** KEINE Treffer (die alte Zeile `r["ur22_score"] = r.get("objective_score")` darf nicht mehr existieren)
