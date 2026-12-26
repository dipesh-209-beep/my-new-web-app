"use client";

import { useRef } from "react";
import { LayersIcon } from "@/components/icons/TransitIcons";
import { CONGESTION_COLORS, CONGESTION_LEGEND, CONGESTION_LEGEND_OUTLINE } from "@/lib/constants";
import LayerToggle from "@/components/ui/LayerToggle";
import { CongestionProvenance } from "@/types/route";

const DAY_LABELS = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
const HOUR_BUCKETS = [0, 3, 6, 9, 12, 15, 18, 21];

// Shown when the API didn't send a provenance note (e.g. an older cached
// response). Kept here so the disclosure can never be silently absent.
const FALLBACK_PROVENANCE_NOTE =
  "Estimated, not measured. This legacy aggregate may contain OSRM baseline " +
  "estimates, older route-search OSRM durations, and synthetic demo values. " +
  "Row-level provenance was not preserved, so these sources cannot be " +
  "reliably distinguished. There is no live or real-time traffic feed. " +
  "Severity bands are heuristic, not calibrated traffic levels, and a green " +
  "segment does not guarantee a clear road.";

function formatHour(hour: number): string {
  const period = hour < 12 ? "AM" : "PM";
  const display = hour % 12 === 0 ? 12 : hour % 12;
  return `${display}${period}`;
}

interface CongestionPanelProps {
  enabled: boolean;
  onToggle: () => void;
  // null = "now" (server picks the current Nepal-time bucket); a picked
  // value overrides it so the user can browse other times of day.
  dayOfWeek: number | null;
  hourBucket: number | null;
  onDayChange: (day: number | null) => void;
  onHourChange: (hour: number | null) => void;
  loading?: boolean;
  segmentCount: number;
  hasSeededOnly: boolean;
  /** True when the last load failed; distinct from "no data", so an empty
   * overlay never reads as "checked, roads clear". */
  error?: boolean;
  /** API-reported provenance (derived/not-live). Falls back to a constant
   * honest note when absent. */
  provenance?: CongestionProvenance | null;
}

export default function CongestionPanel({
  enabled,
  onToggle,
  dayOfWeek,
  hourBucket,
  onDayChange,
  onHourChange,
  loading,
  segmentCount,
  hasSeededOnly,
  error = false,
  provenance = null,
}: CongestionPanelProps) {
  const isCustomTime = dayOfWeek !== null || hourBucket !== null;
  const provenanceNote = provenance?.note?.trim() || FALLBACK_PROVENANCE_NOTE;
  const hourSelectRef = useRef<HTMLSelectElement>(null);

  let summary: string;
  if (loading) {
    summary = "Loading…";
  } else if (segmentCount === 0) {
    summary = error
      ? "Couldn't load congestion estimates. The overlay may be incomplete."
      : "No congestion estimate for this time.";
  } else {
    const noun = segmentCount === 1 ? "segment estimate" : "segment estimates";
    const baseline = hasSeededOnly ? " All are free-flow baseline (OSRM), not reported congestion." : "";
    const refresh = error ? " Couldn't refresh; showing an earlier estimate." : "";
    summary = `${segmentCount} ${noun}.${baseline}${refresh}`;
  }

  // Concise text for the polite live region below. Deliberately a separate,
  // shorter phrasing from the visible caption (mirroring RouteResultPanel's
  // statusSummary), driven by segmentCount/error rather than `loading`: a
  // populated overlay keeps the same message while a background refresh is
  // in flight, so the three-minute poll does not re-announce. Only the first
  // load -- no segments yet -- reports that loading is under way.
  let statusMessage: string;
  if (segmentCount === 0) {
    if (loading) {
      statusMessage = "Loading congestion estimates…";
    } else if (error) {
      statusMessage = "Congestion estimates failed to load. The overlay may be incomplete.";
    } else {
      statusMessage = "No congestion segments for this time.";
    }
  } else {
    const noun = segmentCount === 1 ? "congestion segment" : "congestion segments";
    const baseline = hasSeededOnly ? " Free-flow baseline only." : "";
    const refresh = error ? " Refresh failed; showing earlier data." : "";
    statusMessage = `${segmentCount} ${noun}.${baseline}${refresh}`;
  }

  return (
    <div className="flex flex-col gap-3 rounded-xl border border-route-line bg-surface-raised p-4 shadow-card">
      <LayerToggle
        icon={<LayersIcon size={14} />}
        iconColorClass="text-accent-orange"
        iconBgClass="bg-accent-orange/10"
        activeBgClass="bg-accent-orange"
        hoverClass="hover:border-accent-orange hover:text-accent-orange"
        title="Traffic"
        subtitle="Estimated congestion overlay"
        enabled={enabled}
        onToggle={onToggle}
      />

      {enabled && (
        <>
          <p className="text-xs text-ink-secondary">{provenanceNote}</p>

          <p className="text-xs text-ink-tertiary">
            Reference overlay only. These derived estimates are not used to rank route results.
            Lines are drawn straight between each segment&apos;s two stops, not along roads.
            Congestion-aware route ranking is temporarily disabled pending data validation.
          </p>

          <div className="flex flex-wrap items-center gap-2 text-xs">
            <label htmlFor="congestion-day" className="sr-only">
              Day of week
            </label>
            <select
              id="congestion-day"
              value={dayOfWeek ?? "now"}
              onChange={(e) => onDayChange(e.target.value === "now" ? null : Number(e.target.value))}
              className="min-h-11 rounded-md border border-route-line bg-white px-2 py-1 text-ink"
            >
              <option value="now">Today</option>
              {DAY_LABELS.map((label, i) => (
                <option key={label} value={i}>
                  {label}
                </option>
              ))}
            </select>
            <label htmlFor="congestion-hour" className="sr-only">
              Time of day
            </label>
            <select
              id="congestion-hour"
              ref={hourSelectRef}
              value={hourBucket ?? "now"}
              onChange={(e) => onHourChange(e.target.value === "now" ? null : Number(e.target.value))}
              className="min-h-11 rounded-md border border-route-line bg-white px-2 py-1 text-ink"
            >
              <option value="now">Now</option>
              {HOUR_BUCKETS.map((h) => (
                <option key={h} value={h}>
                  {formatHour(h)}–{formatHour((h + 3) % 24)}
                </option>
              ))}
            </select>
            {isCustomTime && (
              <button
                type="button"
                onClick={() => {
                  // The Reset button unmounts with its own condition, so
                  // focus the surviving time control while the button is
                  // still mounted rather than letting focus fall to <body>.
                  hourSelectRef.current?.focus();
                  onDayChange(null);
                  onHourChange(null);
                }}
                className="inline-flex min-h-11 items-center text-accent-orange hover:underline"
              >
                Reset to now
              </button>
            )}
          </div>

          {/* Discrete severity swatches, not a continuous gradient: the map
              paints each segment with its severity's colour, so a smooth bar
              here would imply a scale the map doesn't draw. Text labels carry
              the meaning independently of colour. */}
          <div className="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-ink-secondary">
            {CONGESTION_LEGEND.map(({ level, label }) => (
              <span key={level} className="inline-flex items-center gap-1.5">
                <span
                  aria-hidden
                  data-congestion-swatch={level}
                  className="h-2 w-6 shrink-0 rounded-sm"
                  style={{
                    background: CONGESTION_COLORS[level],
                    // Bounds each swatch so the legend object stays
                    // perceivable on white (1.4.11); the fills themselves are
                    // not all >=3:1.
                    border: `1px solid ${CONGESTION_LEGEND_OUTLINE}`,
                  }}
                />
                {label}
              </span>
            ))}
          </div>

          <p className="font-mono text-xs text-ink-secondary">{summary}</p>

          {/* The one polite live region for this panel (D4). It stays mounted
              for as long as the layer is on, so a changed message is a text
              update in an already-present region rather than a region created
              in the same commit as its text. Kept sr-only so the visible
              caption's wording is untouched and nothing is announced twice. */}
          <p role="status" aria-live="polite" className="sr-only">
            {statusMessage}
          </p>
        </>
      )}
    </div>
  );
}
