//! The order a date of the log tables is written in, as the settings name it: what the Settings window offers.
//! Free of Sciter; what D takes of it is `utils/date_order`.

// The pattern of each order, in the order they are offered: letters, not translated
const patterns = { ymd: "YYYY/MM/DD", dmy: "DD/MM/YYYY", mdy: "MM/DD/YYYY" };

// The setting as saved, "system" for one it does not know
export function dateOrderSetting(value) {
    return value === "system" || Object.hasOwn(patterns, value) ? value : "system";
}

// The choices in the order shown: { value, pattern }; the pattern of "system" is that of `system`, the order the system writes
export function dateOrderChoices(system) {
    const ofSystem = Object.hasOwn(patterns, system) ? patterns[system] : patterns.ymd;
    return [{ value: "system", pattern: ofSystem }, ...Object.entries(patterns).map(([value, pattern]) => ({ value, pattern }))];
}
