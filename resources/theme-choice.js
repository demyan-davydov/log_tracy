//! The theme of the settings and the theme the windows are shown in: the setting "system" follows the appearance of the
//! system, "light" and "dark" are as they say. Pure, for the tests; `theme.js` applies the result to a page, `platform.js`
//! tells the appearance of the system.

// The setting as saved, "system" for one it does not know
export function themeSetting(value) {
    return value === "light" || value === "dark" ? value : "system";
}

// "light" | "dark": what the setting `value` shows while the appearance of the system is `system`
export function effectiveTheme(value, system) {
    const setting = themeSetting(value);
    if (setting !== "system") return setting;
    return system === "dark" ? "dark" : "light";
}
