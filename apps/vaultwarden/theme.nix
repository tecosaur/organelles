{ accent }:

# Replaces the web vault's blues with shades of the site's accent, and tints its greys.
# The vault reads its older variables as rgb(var(--x) / a), so they are set to
# "from <colour> r g b" for the browser to convert. html:root and html.theme_dark
# take precedence over the vault's own :root and .theme_dark.

let
  shade = l: c: "oklch(from ${accent.primary} ${l} calc(c * ${c}) h)";
  tint = l: c: "oklch(from ${accent.primary} ${l} ${c} h)";
  rgb = colour: "from ${colour} r g b";
in ''
  html:root {
    --color-brand-050: ${shade "0.97" "0.15"};
    --color-brand-100: ${shade "0.93" "0.3"};
    --color-brand-200: ${shade "0.88" "0.45"};
    --color-brand-300: ${shade "0.81" "0.65"};
    --color-brand-400: ${shade "0.74" "0.85"};
    --color-brand-500: ${shade "0.64" "1"};
    --color-brand-600: ${shade "0.57" "1"};
    --color-brand-700: ${shade "0.47" "0.9"};
    --color-brand-800: ${shade "0.41" "0.85"};
    --color-brand-900: ${shade "0.34" "0.7"};
    --color-brand-950: ${shade "0.28" "0.55"};
    --color-gray-050: ${tint "0.985" "0.004"};
    --color-gray-100: ${tint "0.94" "0.01"};
    --color-gray-200: ${tint "0.9" "0.012"};
    --color-gray-300: ${tint "0.82" "0.015"};
    --color-gray-400: ${tint "0.68" "0.018"};
    --color-gray-500: ${tint "0.55" "0.02"};
    --color-gray-600: ${tint "0.45" "0.02"};
    --color-gray-700: ${tint "0.37" "0.02"};
    --color-gray-800: ${tint "0.28" "0.02"};
    --color-gray-900: ${tint "0.21" "0.02"};
    --color-gray-950: ${tint "0.13" "0.015"};
    --color-primary-100: ${rgb (shade "0.93" "0.3")};
    --color-primary-600: ${rgb (shade "0.47" "0.9")};
    --color-primary-700: ${rgb (shade "0.38" "0.8")};
    --color-background-alt: ${rgb (tint "0.97" "0.008")};
    --color-background-alt2: ${rgb (shade "0.47" "0.9")};
    --color-secondary-100: ${rgb (tint "0.93" "0.01")};
    --color-secondary-300: ${rgb (tint "0.76" "0.015")};
    --color-secondary-500: ${rgb (tint "0.53" "0.02")};
    --color-secondary-600: ${rgb (tint "0.48" "0.02")};
    --color-secondary-700: ${rgb (tint "0.4" "0.02")};
    --color-text-main: ${rgb (tint "0.24" "0.015")};
    --color-text-muted: ${rgb (tint "0.52" "0.02")};
    --color-shadow: ${rgb (tint "0.76" "0.015")};
    --color-hover-default: rgb(${rgb (shade "0.47" "0.9")} / 0.1);
    --color-bw-blue: ${rgb (shade "0.5" "1")};
    --color-illustration-outline: ${rgb (shade "0.28" "0.55")};
    --color-illustration-bg-primary: ${rgb (shade "0.93" "0.3")};
    --color-illustration-bg-secondary: ${rgb (shade "0.84" "0.55")};
    --color-illustration-logo: ${rgb (shade "0.5" "1")};
  }
  html.theme_dark {
    --color-background: ${rgb (tint "0.25" "0.02")};
    --color-background-alt: ${rgb (tint "0.2" "0.02")};
    --color-background-alt2: ${rgb (tint "0.31" "0.02")};
    --color-background-alt3: ${rgb (tint "0.33" "0.02")};
    --color-background-alt4: ${rgb (tint "0.2" "0.02")};
    --color-primary-100: ${rgb (shade "0.3" "0.45")};
    --color-primary-300: ${rgb (shade "0.45" "0.8")};
    --color-primary-600: ${rgb (shade "0.74" "0.75")};
    --color-primary-700: ${rgb (shade "0.85" "0.45")};
    --color-secondary-100: ${rgb (tint "0.33" "0.02")};
    --color-secondary-300: ${rgb (tint "0.45" "0.02")};
    --color-secondary-500: ${rgb (tint "0.6" "0.018")};
    --color-secondary-600: ${rgb (tint "0.67" "0.016")};
    --color-secondary-700: ${rgb (tint "0.72" "0.014")};
    --color-text-main: ${rgb (tint "0.96" "0.006")};
    --color-text-muted: ${rgb (tint "0.68" "0.018")};
    --color-text-contrast: ${rgb (tint "0.2" "0.02")};
    --color-hover-default: rgb(${rgb (shade "0.85" "0.45")} / 0.1);
    --color-bw-blue: ${rgb (shade "0.5" "1")};
    --color-illustration-outline: ${rgb (shade "0.5" "1")};
    --color-illustration-bg-primary: ${rgb (shade "0.85" "0.45")};
    --color-illustration-bg-secondary: ${rgb (shade "0.74" "0.75")};
  }
''
