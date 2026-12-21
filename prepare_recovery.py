#!/usr/bin/env python3
"""Prepare a private Recovery profile from the user's WHOOP export."""

import argparse
import csv
from datetime import datetime
from io import TextIOWrapper
import json
import math
from pathlib import Path, PurePosixPath
from statistics import median
from zipfile import ZipFile

import numpy as np


def read_cycles(path):
    with ZipFile(path) as archive:
        member = next((name for name in archive.namelist() if
                       PurePosixPath(name).name.lower() == "physiological_cycles.csv"), None)
        if member is None:
            raise ValueError("The archive has no physiological_cycles.csv.")
        with archive.open(member) as entries:
            for row in csv.DictReader(TextIOWrapper(entries, encoding="utf-8-sig")):
                try:
                    start = datetime.fromisoformat(row["Cycle start time"])
                    wake = datetime.fromisoformat(row["Wake onset"])
                    hrv, rhr, sleep, score = [
                        float(row[field]) for field in (
                            "Heart rate variability (ms)", "Resting heart rate (bpm)",
                            "Asleep duration (min)", "Recovery score %",
                        )
                    ]
                except (ValueError, TypeError, KeyError):
                    continue
                if all(math.isfinite(v) for v in (hrv, rhr, sleep, score)) and (
                    hrv > 0 and rhr > 0 and 0 < sleep < 1440 and 0 <= score <= 100
                ):
                    yield start, wake, hrv, rhr, sleep, score


def read_sleep_archive(path):
    columns = {
        "light": "Light sleep duration (min)", "deep": "Deep (SWS) duration (min)",
        "rem": "REM duration (min)", "awake": "Awake duration (min)",
        "need": "Sleep need (min)", "debt": "Sleep debt (min)",
        "efficiency": "Sleep efficiency %", "consistency": "Sleep consistency %",
        "performance": "Sleep performance %",
    }

    def timestamp(value, zone):
        stamp = datetime.fromisoformat(value)
        if stamp.tzinfo is None:
            # WHOOP exports local clock times with a separate UTC offset.
            stamp = datetime.fromisoformat(value + (zone.removeprefix("UTC") or "+00:00"))
        return stamp.timestamp()

    sessions = {}
    with ZipFile(path) as archive:
        member = next((name for name in archive.namelist() if PurePosixPath(name).name.lower() == "sleeps.csv"), None)
        if member is None:
            return []
        with archive.open(member) as entries:
            for row in csv.DictReader(TextIOWrapper(entries, encoding="utf-8-sig")):
                try:
                    zone = row.get("Cycle timezone", "")
                    start = timestamp(row["Sleep onset"], zone)
                    end = timestamp(row["Wake onset"], zone)
                    minutes = float(row["Asleep duration (min)"])
                except (ValueError, TypeError, KeyError, OSError, OverflowError):
                    continue
                if end <= start or not math.isfinite(minutes) or not 0 <= minutes < 1440:
                    continue
                session = {"start": start, "end": end, "minutes": minutes, "isNap": row.get("Nap", "").lower() == "true"}
                for key, field in columns.items():
                    try:
                        value = float(row.get(field, ""))
                    except (ValueError, TypeError):
                        continue
                    if math.isfinite(value) and value >= 0:
                        session[key] = value
                sessions[start] = session
    return [sessions[key] for key in sorted(sessions)]


def read_journal_archive(path):
    with ZipFile(path) as archive:
        files = {PurePosixPath(name).name.lower(): name for name in archive.namelist()}
        if not {"journal_entries.csv", "physiological_cycles.csv"} <= files.keys():
            return []
        with archive.open(files["physiological_cycles.csv"]) as entries:
            dates = {row["Cycle start time"]: row["Wake onset"][:10]
                     for row in csv.DictReader(TextIOWrapper(entries, encoding="utf-8-sig"))
                     if row.get("Wake onset") and row.get("Recovery score %")}
        with archive.open(files["journal_entries.csv"]) as entries:
            answers = {}
            for row in csv.DictReader(TextIOWrapper(entries, encoding="utf-8-sig")):
                wake_day = dates.get(row["Cycle start time"])
                habit = row["Question text"].strip()
                value = row["Answered yes"].lower()
                if not wake_day or not habit or value not in ("true", "false"):
                    continue
                answer = {"day": wake_day, "habit": habit, "answer": value == "true"}
                if note := row.get("Notes", "").strip():
                    answer["note"] = note
                answers[wake_day, habit] = answer
    return [answers[key] for key in sorted(answers)]


def ride_peak_heart_rate(path):
    """Suggest a max from sustained workouts without relying on one peak."""
    peaks = {}
    with ZipFile(path) as archive:
        member = next((name for name in archive.namelist() if
                       PurePosixPath(name).name.lower() == "workouts.csv"), None)
        if member is not None:
            with archive.open(member) as entries:
                for row in csv.DictReader(TextIOWrapper(entries, encoding="utf-8-sig")):
                    try:
                        day = datetime.fromisoformat(row["Workout start time"]).date()
                        duration = float(row["Duration (min)"])
                        peak = float(row["Max HR (bpm)"])
                    except (ValueError, TypeError, KeyError):
                        continue
                    if math.isfinite(duration) and duration >= 5 and 80 <= peak <= 240:
                        peaks[day] = max(peaks.get(day, 0), round(peak))
    return sorted(peaks.values(), reverse=True)[2] if len(peaks) >= 3 else None


def fit(rows, targets, alpha=10, link="logit"):
    design = np.asarray(rows)
    center = np.median(design, axis=0)
    scale = np.std(design, axis=0)
    scale = np.where(scale > 0, scale, 1.0)
    z = np.column_stack([np.ones(len(design)), (design - center) / scale])
    target = np.asarray(targets) / 100
    if link == "logit":
        target = np.clip(target, .005, .995)
        target = np.log(target / (1 - target))
    ridge = np.eye(z.shape[1]) * alpha
    ridge[0, 0] = 0
    coefficients = np.linalg.solve(z.T @ z + ridge, z.T @ target)
    return {"center": center.tolist(), "scale": scale.tolist(), "weights": coefficients.tolist(),
            "link": link}


def predict(model, features):
    center, scale, weights = (np.asarray(model[key]) for key in ("center", "scale", "weights"))
    z = ((np.asarray(features) - center) / scale) @ weights[1:] + weights[0]
    if model["link"] == "logit":
        return 100 / (1 + np.exp(-np.clip(z, -30, 30)))
    return 100 * np.clip(z, 0, 1)


def select_model(train, targets):
    """Choose using expanding windows inside the training period only."""
    folds = [(int(len(train) * first), int(len(train) * last))
             for first, last in ((.48, .64), (.64, .82), (.82, 1.0))]
    candidates = []
    for link in ("logit", "linear"):
        for alpha in (.1, 1, 4, 10, 24):
            errors = []
            for start, end in folds:
                model = fit(train[:start], targets[:start], alpha, link)
                errors.extend(abs(predict(model, train[start:end]) - targets[start:end]))
            candidates.append((float(np.mean(errors)), alpha, link))
    return min(candidates)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export", type=Path)
    parser.add_argument("profile", type=Path)
    args = parser.parse_args()
    raw = sorted(set(read_cycles(args.export)), key=lambda row: row[0].replace(tzinfo=None))
    # Recovery belongs to the morning it was scored. Preserve the exported wake date.
    # If a wake date has two cycles, keep the later wake time.
    nights = {}
    for row in raw:
        wake = row[1].replace(tzinfo=None)
        key = wake.date().isoformat()
        if key not in nights or wake >= nights[key][1].replace(tzinfo=None):
            nights[key] = row
    nights = [nights[day] for day in sorted(nights)]
    features, with_sleep, scores, history = [], [], [], []
    for idx, (_, wake, hrv, rhr, duration, score) in enumerate(nights):
        week = [n for n in nights[:idx] if (wake.date() - n[1].date()).days <= 28]
        history.append({"day": wake.date().isoformat(), "score": round(score),
                        "hrv": hrv, "restingHeartRate": rhr, "sleepMinutes": duration})
        if len(week) < 10:
            continue
        hrv0 = median(row[2] for row in week)
        rhr0 = median(row[3] for row in week)
        primary = [math.log(hrv), rhr, math.log(hrv / hrv0), rhr - rhr0]
        features.append(primary)
        with_sleep.append(primary[:2] + [duration] + primary[2:])
        scores.append(score)

    if len(scores) < 60:
        parser.error("At least 60 eligible nights are required for personalized fitting.")

    cut = int(len(scores) * .8)
    actual = np.asarray(scores[cut:])
    evaluation = {}
    production = {}
    for name, inputs in (("overnight", features), ("withSleep", with_sleep)):
        train_error, alpha, link = select_model(inputs[:cut], scores[:cut])
        reference = predict(fit(inputs[:cut], scores[:cut]), inputs[cut:])
        estimate = predict(fit(inputs[:cut], scores[:cut], alpha, link), inputs[cut:])
        # The original model remains installed. Challenger results are diagnostic
        # and do not turn the reserved test block into a tuning set.
        production[name] = fit(inputs, scores)
        evaluation[name] = {
            "error": float(np.mean(np.abs(reference - actual))),
            "matchingBands": int(np.sum(np.digitize(reference, [34, 67]) ==
                                        np.digitize(actual, [34, 67]))),
            "challengerError": float(np.mean(np.abs(estimate - actual))),
            "challengerMatchingBands": int(np.sum(np.digitize(estimate, [34, 67]) ==
                                                  np.digitize(actual, [34, 67]))),
            "rollingValidationError": train_error, "alpha": alpha, "link": link,
            "count": len(actual),
        }
    recent = nights[-28:]
    # Find the center of wake times without a midnight discontinuity.
    wake_minutes = [(row[1].hour * 60 + row[1].minute - 240) % 1440 + 240 for row in nights]
    wake_minute = round(median(wake_minutes)) % 1440
    profile = {
        "version": 1, "wakeMinute": wake_minute,
        "hrvBaseline": median(row[2] for row in recent),
        "restingHeartRateBaseline": median(row[3] for row in recent),
        "ridePeakHeartRate": ride_peak_heart_rate(args.export),
        "overnight": production["overnight"], "withSleep": production["withSleep"],
        "evaluation": evaluation, "history": history, "sleepArchive": read_sleep_archive(args.export), "journalArchive": read_journal_archive(args.export),
    }
    args.profile.write_text(json.dumps(profile, separators=(",", ":"), allow_nan=False) + "\n",
                            encoding="utf-8")
    print(f"Prepared {len(history)} historical nights and fitted {len(scores)} eligible nights.")
    for name, item in evaluation.items():
        print(f"{name}: installed model MAE {item['error']:.2f}, matched "
              f"{item['matchingBands']}/{item['count']} bands; challenger MAE "
              f"{item['challengerError']:.2f}, matched {item['challengerMatchingBands']}/{item['count']}")


if __name__ == "__main__":
    main()
