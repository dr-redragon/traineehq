/**
 * How a register runs its days: check-in, feedback and certificates.
 *
 * Stored in the register's own data (`settings.options`) beside its lists, so
 * any editor can change them and every change is versioned with the rest.
 * The server reads the same object when an attendee checks in or gives
 * feedback, and enforces it there: a setting that only hid a button would be
 * a suggestion, not a setting.
 *
 * Only what is stored differs from the defaults. A register that never
 * changes anything follows the defaults if they improve. A copy of
 * register-app/src/lib/register/options.ts (The Register app), whose
 * app-register-api enforces it on check-in and feedback here too.
 */

export type EmailMode = "required" | "optional" | "off";
export type CertificateMode = "after-feedback" | "manual" | "off";

/**
 * A box a delegate may tick at sign-in to let the organisers keep their email
 * for something beyond this one event. Never ticked in advance: consent under
 * UK GDPR is an opt-in, so the form always shows them empty.
 */
export interface ConsentBox {
  id: string;
  label: string;
}

export const MAX_CONSENT_BOXES = 5;
export const MAX_CONSENT_LABEL = 160;

export const DEFAULT_CONSENTS: ConsentBox[] = [
  { id: "future-events", label: "Email me about future events from these organisers" },
];

export interface DayOptions {
  /** Attendees sign themselves in from the QR code. Off: only organisers mark people present. */
  qrCheckIn: boolean;
  /** Somebody not on the list can add themselves when they sign in. */
  selfEnrol: boolean;
  /** Ask for grade or role at sign-in. */
  askGrade: boolean;
  /** Ask for an email at sign-in: needed to send certificates. */
  askEmail: EmailMode;
  /** Collect feedback after each day. */
  feedback: boolean;
  /**
   * after-feedback: each attendee's certificate is emailed automatically the
   *                 moment their feedback is in.
   * manual:         organisers send certificates from the day's page.
   * off:            no certificates at all.
   */
  certificates: CertificateMode;
  /**
   * Events only: the consent boxes on the sign-in form. Empty means none:
   * every address is used for this event and deleted after it.
   */
  consents: ConsentBox[];
}

export const DEFAULT_OPTIONS: DayOptions = {
  qrCheckIn: true,
  selfEnrol: true,
  askGrade: true,
  askEmail: "required",
  feedback: true,
  certificates: "manual",
  consents: DEFAULT_CONSENTS,
};

/** Stored boxes, cleaned: real labels, safe unique ids, no more than the limit. */
export function readConsents(raw: unknown): ConsentBox[] {
  if (!Array.isArray(raw)) return DEFAULT_CONSENTS;
  const seen = new Set<string>();
  const out: ConsentBox[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const { id, label } = item as Record<string, unknown>;
    const cleanLabel = String(label ?? "").replace(/\s+/g, " ").trim().slice(0, MAX_CONSENT_LABEL);
    const cleanId = String(id ?? "").toLowerCase().replace(/[^a-z0-9-]/g, "").slice(0, 40);
    if (!cleanLabel || !cleanId || seen.has(cleanId)) continue;
    seen.add(cleanId);
    out.push({ id: cleanId, label: cleanLabel });
    if (out.length === MAX_CONSENT_BOXES) break;
  }
  return out;
}

/** A fresh id for a new box. */
export function consentId(existing: ConsentBox[]): string {
  let n = existing.length + 1;
  while (existing.some((c) => c.id === `box-${n}`)) n++;
  return `box-${n}`;
}

const EMAIL_MODES: EmailMode[] = ["required", "optional", "off"];
const CERT_MODES: CertificateMode[] = ["after-feedback", "manual", "off"];

/**
 * Read stored options, whatever is stored, into a whole and consistent set.
 *
 * Two rules hold whatever was saved: automatic certificates need feedback to
 * trigger them, and any certificate needs an address to go to. A stored
 * combination that breaks one is corrected here rather than trusted, so the
 * server and every screen agree on what actually happens.
 */
export function readOptions(raw: unknown): DayOptions {
  const r = (raw && typeof raw === "object" && !Array.isArray(raw) ? raw : {}) as Record<string, unknown>;
  const bool = (k: Exclude<keyof DayOptions, "consents">) => (typeof r[k] === "boolean" ? r[k] as boolean : DEFAULT_OPTIONS[k] as boolean);
  const o: DayOptions = {
    qrCheckIn: bool("qrCheckIn"),
    selfEnrol: bool("selfEnrol"),
    askGrade: bool("askGrade"),
    askEmail: EMAIL_MODES.includes(r.askEmail as EmailMode) ? r.askEmail as EmailMode : DEFAULT_OPTIONS.askEmail,
    feedback: bool("feedback"),
    certificates: CERT_MODES.includes(r.certificates as CertificateMode) ? r.certificates as CertificateMode : DEFAULT_OPTIONS.certificates,
    consents: readConsents(r.consents),
  };
  if (o.certificates === "after-feedback" && !o.feedback) o.certificates = "manual";
  if (o.askEmail === "off" && o.certificates === "after-feedback") o.certificates = "manual";
  return o;
}

/** Only what differs from the defaults, for storing. */
export function optionsToStore(o: DayOptions): Partial<DayOptions> {
  const clean = readOptions(o);
  const out: Partial<DayOptions> = {};
  for (const k of Object.keys(DEFAULT_OPTIONS) as (keyof DayOptions)[]) {
    if (JSON.stringify(clean[k]) !== JSON.stringify(DEFAULT_OPTIONS[k])) (out as Record<string, unknown>)[k] = clean[k];
  }
  return out;
}

/** The options of a register's data blob (`settings.options`). */
export function optionsOf(blob: { settings?: { options?: unknown } } | null | undefined): DayOptions {
  return readOptions(blob?.settings?.options);
}
