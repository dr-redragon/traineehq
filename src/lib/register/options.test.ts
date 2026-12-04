import { describe, expect, it } from "vitest";
import { DEFAULT_CONSENTS, DEFAULT_OPTIONS, consentId, optionsOf, optionsToStore, readConsents, readOptions } from "./options";

/*
 * The server enforces these settings when somebody scans the code or sends
 * feedback, so whatever is stored has to come back as a whole, consistent set.
 */
describe("day options", () => {
  it("are the defaults when nothing, or nonsense, is stored", () => {
    for (const raw of [undefined, null, "x", [], 4, {}]) expect(readOptions(raw)).toEqual(DEFAULT_OPTIONS);
    expect(readOptions({ qrCheckIn: "no", askEmail: "sometimes", certificates: "daily" })).toEqual(DEFAULT_OPTIONS);
  });

  it("keep what was chosen", () => {
    expect(readOptions({ qrCheckIn: false, askEmail: "optional", certificates: "off" }))
      .toMatchObject({ qrCheckIn: false, askEmail: "optional", certificates: "off" });
  });

  it("never send certificates automatically without feedback to trigger them", () => {
    expect(readOptions({ feedback: false, certificates: "after-feedback" }).certificates).toBe("manual");
  });

  it("never send certificates automatically without an address to send them to", () => {
    expect(readOptions({ askEmail: "off", certificates: "after-feedback" }).certificates).toBe("manual");
    expect(readOptions({ askEmail: "optional", certificates: "after-feedback" }).certificates).toBe("after-feedback");
  });

  it("store only what differs from the defaults", () => {
    expect(optionsToStore(DEFAULT_OPTIONS)).toEqual({});
    expect(optionsToStore({ ...DEFAULT_OPTIONS, qrCheckIn: false })).toEqual({ qrCheckIn: false });
  });

  it("are read from a register's data", () => {
    expect(optionsOf({ settings: { options: { feedback: false } } }).feedback).toBe(false);
    expect(optionsOf(null)).toEqual(DEFAULT_OPTIONS);
  });

  it("keep consent boxes clean: real labels, unique safe ids, five at most", () => {
    expect(readConsents(undefined)).toEqual(DEFAULT_CONSENTS);
    expect(readConsents([])).toEqual([]);
    const many = Array.from({ length: 8 }, (_, i) => ({ id: `b${i}`, label: `Box ${i}` }));
    expect(readConsents(many)).toHaveLength(5);
    expect(readConsents([
      { id: "A b!", label: "  Newsletter   please " },
      { id: "ab", label: "duplicate id" },
      { id: "x", label: "   " },
      "nonsense",
    ])).toEqual([{ id: "ab", label: "Newsletter please" }]);
  });

  it("store no boxes as an empty list, and the default boxes as nothing", () => {
    expect(optionsToStore({ ...DEFAULT_OPTIONS, consents: [] })).toEqual({ consents: [] });
    expect(optionsToStore({ ...DEFAULT_OPTIONS, consents: [...DEFAULT_CONSENTS] })).toEqual({});
    expect(readOptions({ consents: [] }).consents).toEqual([]);
  });

  it("give a new box an id nobody has", () => {
    expect(consentId([{ id: "box-2", label: "x" }])).toBe("box-3");
    expect(consentId([{ id: "box-1", label: "x" }, { id: "box-3", label: "y" }])).toBe("box-4");
  });
});
