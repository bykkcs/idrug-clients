"use strict";

// The agent and standalone demo serve the same catalog. Only a service ID,
// a device and a route are stored for each service preference.
let catalog = [],
  scope = "*";
const serviceByID = (id) => catalog.find((s) => s.id === id);
const serviceRules = () => plan.config.services || [];
const serviceRule = (id, mac) => serviceRules().find((r) => r.device === mac && r.service === id);
const domainCount = (n) =>
  n.toLocaleString("ru-RU") +
  (n % 100 >= 11 && n % 100 <= 14
    ? " доменов"
    : n % 10 === 1
      ? " домен"
      : n % 10 >= 2 && n % 10 <= 4
        ? " домена"
        : " доменов");

function serviceMark(s) {
  const signs = {
    youtube:
      '<rect x="1" y="4" width="22" height="16" rx="5" fill="#ee2337"/><path d="M10 8v8l6.5-4Z" fill="white"/>',
    telegram:
      '<circle cx="12" cy="12" r="11.5" fill="#219fdf"/><path fill="white" d="M5 11.6 18 6.5q1-.5.8.9l-2.1 10q-.2.9-1.2.4l-4.9-3.5 4.7-4.7q.5-.5-.3-.2l-6.5 3.9-3.4-1q-1-.4-.1-.7"/>',
    discord:
      '<rect width="24" height="24" rx="8" fill="#5764ef"/><path d="M6.5 7q1.9-1 3.4-1l.5 1h3.2l.5-1q1.6 0 3.4 1 2.5 4 2.2 8-1 1.2-4.1 2.4l-1-1.6 1.4-.7-.5-.4q-3.5 1.6-7 0l-.5.4 1.4.7-1 1.6Q5.5 16.3 4.3 15q-.3-4 2.2-8" fill="white"/><g fill="#5764ef"><ellipse cx="9.4" cy="12" rx="1.25" ry="1.5"/><ellipse cx="14.6" cy="12" rx="1.25" ry="1.5"/></g>',
    steam:
      '<circle cx="12" cy="12" r="12" fill="#1b4163"/><g fill="none" stroke="white"><circle cx="15.7" cy="8.7" r="4" stroke-width="1.5"/><circle cx="15.7" cy="8.7" r="2"/><circle cx="8.3" cy="16.1" r="2.7"/><path d="m.6 12 7.6 4m.5-1.7L13 9.7m-2.7 6.7 5.3-4.1" stroke-width="2.2"/></g>',
    netflix:
      '<rect width="24" height="24" rx="6" fill="#1d191b"/><path d="M8 19V5l8 14V5" stroke="#ff343c" stroke-width="3" fill="none"/>',
    spotify:
      '<circle cx="12" cy="12" r="12" fill="#28d366"/><path d="M5 8Q13 5 20 9M6 12Q12 10 18.5 13M7 16Q12 14.5 17 17" stroke="#102819" stroke-width="2" stroke-linecap="round" fill="none"/>',
    twitch:
      '<path fill="#9150ff" d="M3 1h20v15l-6 6h-6l-3 2H5v-4H1V6Z"/><path fill="white" d="M5 4h15v10l-4 4h-5l-3 2v-2H5Z"/><path stroke="#9050ff" stroke-width="2" d="M11 7v6m5-6v6"/>',
  };

  const letters = {
    instagram: "IG",
    facebook: "f",
    whatsapp: "WA",
    twitter: "𝕏",
    openai: "AI",
    tiktok: "♪",
    linkedin: "in",
    xai: "x",
    google: "G",
    snapchat: "S",
    github: "GH",
    gemini: "✦",
    spotify: "S",
    signal: "Si",
    claude: "C",
    notebooklm: "N",
    soundcloud: "SC",
  };
  if (s.id === "blocked") return `<span class="mark smart-mark">${icon("layers", 23)}</span>`;
  if (s.id === "playstation") return `<span class="mark playstation">${icon("gamepad-2", 27)}</span>`;
  if (!Object.hasOwn(signs, s.id)) {
    const mark = letters[s.id] || s.name.slice(0, 1).toUpperCase();
    const tone = [...s.id].reduce((n, c) => n + c.charCodeAt(0), 0) % 5;
    return `<span class="mark"><span class="service-letter tone-${tone} mark-${esc(s.id)}" aria-hidden="true">${esc(mark)}</span></span>`;
  }

  return `<span class="mark ${esc(s.id)}"><svg aria-hidden="true" width="28" height="28" viewBox="0 0 24 24">${signs[s.id]}</svg></span>`;
}
