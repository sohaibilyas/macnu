const paths = {
  general: "M4 6h5m4 0h7M4 12h10m4 0h2M4 18h3m4 0h9M9 4v4m9 2v4M7 16v4",
  personalization: "m12 3 2.8 5.9 6.4.9-4.6 4.5 1.1 6.4-5.7-3-5.7 3 1.1-6.4-4.6-4.5 6.4-.9Z",
  permissions: "M12 2 4 5v6q0 7 8 11 8-4 8-11V5Z M8.5 11.5 11 14l5-5",
  updates: "M4 10a8 8 0 0 1 14-3l2 2m0-5v5h-5M20 14A8 8 0 0 1 6 17l-2-2m0 5v-5h5",
  license: "M3 5h18v14H3ZM3 10h18M7 15h4",
  check: "m5 12 5 5 9-10",
  download: "M12 3v12m-5-5 5 5 5-5M4 16v4h16v-4",
  error: "M12 4v10m0 4v1",
  pending: "M12 3a9 9 0 1 1-9 9",
  clock: "M12 3a9 9 0 1 1 0 18 9 9 0 1 1 0-18Zm0 4v5l4 2",
  bluetooth: "m5 6 13 12-6 4V2l6 4L5 18",
  wifi: "M2 8q10-9 20 0M5 12q7-6 14 0m-11 4q4-4 8 0m-4 3v.2",
  menu: "M4 6h16M4 12h16M4 18h16",
  overflow: "m15 5-7 7 7 7",
};

export function settingsIcon(name: keyof typeof paths): string {
  return `<svg aria-hidden="true" focusable="false" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="${paths[name]}"/></svg>`;
}

export function systemItemIcon(label: string): string {
  if (/^bluetooth/i.test(label)) return settingsIcon("bluetooth");
  if (/^wi.?fi/i.test(label)) return settingsIcon("wifi");
  if (/^clock/i.test(label)) return settingsIcon("clock");
  if (/hidden menu bar/i.test(label)) return settingsIcon("overflow");
  return settingsIcon("general");
}
