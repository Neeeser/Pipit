// Pipit browser sensor: observes meeting lifecycle and reports it.
//
// It records nothing, calls no service, and owns no meeting state. If it stops
// working the app falls back to native detection and keeps recording.

// provider.js is loaded as a separate content script and shares this scope, so
// its functions are already defined here. Content scripts cannot be ES modules:
// an `import` statement makes the whole script fail to load, silently.
/* global providerForURL, buildState, shouldSend, meetParticipantName, meetTileName */
/* global controlsFromDocuments, pageTextFromDocuments */
/* global zoomParticipantFromLabel, createSpeakingTracker, createCallSettler */
/* global teamsParticipantFromLabel, teamsParticipantID, slackParticipantFromTile */
/* global discordPersonFromLabel, discordUserIDFromAvatar, discordChannelIDFromHref, discordInCall */
<<<<<<< HEAD
/* global faceTimeInCall, discordUsernameFromTileLabel, discordMuteSwitchState, DISCORD_PANELS */
=======
/* global teamsStage */
/* global faceTimeInCall */
>>>>>>> 40b292d (Read Teams' join screen and lobby from their markers, and keep the accessibility flag off after a stop)
/* global DISCORD_PANEL_SECTION, DISCORD_PANEL_STATUS */

const api = globalThis.browser ?? globalThis.chrome;
const POLL_MS = 500;

// The documents a provider's UI lives in. Zoom renders its whole client inside
// a same-origin iframe, so the top document alone shows nothing but chrome.
function readDocuments() {
  const documents = [document];
  for (const frame of document.querySelectorAll('iframe')) {
    try {
      // Reading through a frame that is being torn down throws, and an
      // exception here would abort the whole tick, so the tab would report no
      // lifecycle state at all rather than a slightly stale roster.
      const doc = frame.contentDocument;
      if (doc && typeof doc.querySelectorAll === 'function') documents.push(doc);
    } catch {
      // Cross-origin. Nothing to read and nothing to report.
    }
  }
  return documents;
}

// One raw tile per participant element the page renders.
//
// Meet names participants in its own resource format and animates a level meter
// inside each tile while that person is audible. The meter's class names are
// obfuscated and rotate, so what gets reported is the class string itself and
// the tracker decides who is talking from whether it keeps changing.
// Names settle once and rarely change, and reading them is the expensive part:
// innerText forces a layout flush, so reading it per tile per 500 ms tick is a
// stream of reflows on the page being recorded. Read once per participant and
// keep it.
const meetNames = new Map();

// Where Meet marks a participant's name; `meetParticipantName` says why each
// is trusted. Icons share the `notranslate` class but are hidden from screen
// readers, and button labels and the name's own tooltip sit inside controls.
const MEET_NAME_EXCLUDED = '[aria-hidden="true"],button,[role="button"],[role="tooltip"]';

// Whether anything from `el` up to the tile is excluded. Bounded at the tile,
// so a container Meet hides above the grid (behind a dialog, say) does not
// reject every name and send each tile to the text fallback.
function excludedWithinTile(el, tile) {
  for (let at = el; at && at !== tile; at = at.parentElement) {
    if (at.matches(MEET_NAME_EXCLUDED)) return true;
  }
  return false;
}

// The name from Meet's own marks, or undefined. No innerText read, so this is
// cheap enough to repeat on every tick.
function readMarkedMeetName(node) {
  const rowLabel = node.getAttribute('role') === 'listitem' ? node.getAttribute('aria-label') : null;
  const nameTexts = [];
  for (const el of node.querySelectorAll('.notranslate')) {
    if (excludedWithinTile(el, node)) continue;
    const text = (el.textContent || '').trim();
    if (text) nameTexts.push(text);
  }
  return meetParticipantName({ rowLabel, nameTexts });
}

function readMeetTiles() {
  // Meet marks the local user's own tile, and finding it matters more than it
  // looks. The remote track is a mixdown of everyone else, so a turn saying the
  // local user held the floor cannot explain a voice heard there. Without this
  // flag their turns compete for remote clusters and put their own name on
  // whoever they talked over.
  // The top document alone, unlike Zoom: Meet renders its client in the page
  // rather than in an iframe, so walking frames here would cost a scan per tick
  // and find nothing.
  const tiles = [];
  for (const node of document.querySelectorAll('[data-participant-id]')) {
    const id = node.getAttribute('data-participant-id');
    if (!id) continue;
    // Only a name that survived the chrome cut is cached, so a row read while
    // the panel was open cannot pin a control's text as somebody's name for
    // the rest of the call. A name from Meet's marks is final. One from the
    // text fallback stays replaceable: a tile read before its name element
    // renders would otherwise keep whatever label the filter let through, and
    // checking the marks again costs no layout flush.
    let entry = meetNames.get(id);
    if (!entry || !entry.marked) {
      const marked = readMarkedMeetName(node);
      if (marked) {
        entry = { name: marked, marked: true };
      } else if (!entry) {
        const fallback = meetTileName(node.innerText);
        if (fallback) entry = { name: fallback, marked: false };
      }
      if (entry) meetNames.set(id, entry);
    }
    const name = entry ? entry.name : undefined;
    // The meter element, by the name Meet currently gives it. When that
    // rotates, the fallback is every class below the tile in one string: the
    // meter's own churn is in there, and the tracker only asks whether the
    // string keeps changing. A menu opening inside the tile also changes it,
    // which costs at most a false blip bounded by the tracker's hold.
    const meter = node.querySelector('[jsname="QgSmzd"]');
    let meterString;
    if (meter) {
      // getAttribute, not className: on an SVG element className is an
      // SVGAnimatedString whose toString is a constant, which would make the
      // meter look permanently still and kill speaking detection silently.
      meterString = meter.getAttribute('class') || '';
    } else {
      const parts = [];
      for (const el of node.querySelectorAll('[class]')) {
        parts.push(el.getAttribute('class'));
      }
      meterString = parts.join('|');
    }
    tiles.push({
      id,
      name: name || undefined,
      // Whether this string is a level meter or the subtree's own churn. A
      // people-panel row has no meter, and the tracker uses this to keep
      // layout from reading as audio while a real meter is available.
      hasMeter: !!meter,
      // Meet writes "You" as the local user's own tile name in English, and a
      // probed live call showed the self tile can render no name at all. A
      // hint, never the only mechanism: the app marks the local user by
      // configured name as well, and nothing structural marks the self tile
      // (the one candidate attribute measured `true` on every tile).
      isSelf: /^you$/i.test(name || ''),
      meter: meterString,
    });
  }
  return tiles;
}

function readZoomTiles() {
  // Zoom gives less than the other two, and the reason is architectural. It
  // decodes in WebAssembly and paints video into a canvas, so there is no
  // per-person audio and no speaking indicator anywhere in the DOM: probed
  // live, the active-speaker highlight is painted pixels. What the client does
  // render, while the participants panel is open, is a row per person with
  // everything in the accessible label: name, role, a trailing `me` on the
  // local user's own row, and the mute switch's state.
  //
  // No identifier exists to key on. The measured build's row ids are list
  // positions, and nothing in the document carries a participant id, so rows
  // are keyed on the display name, marked as such by the `zoom-name:` prefix.
  // Two people sharing a name merge into one roster entry, which is tolerable
  // for what this feeds: Zoom emits no speaking signal, so no turns are ever
  // built from it and no name is ever placed on a voice. The roster is a
  // record of who was in the room, and the mute transitions are evidence.
  const tiles = [];
  for (const doc of readDocuments()) {
    // Older builds keyed rows on a real identifier; keep that path first for
    // wherever it still exists. Scoped to the participants panel, because
    // `data-user-id` alone also matches chat rows and reaction senders.
    const containers = doc.querySelectorAll(
      '[class*="participants-"],[aria-label*="articipants"]'
    );
    for (const panel of containers) {
      for (const node of panel.querySelectorAll('[data-participant-id],[data-user-id]')) {
        const id = node.getAttribute('data-participant-id') || node.getAttribute('data-user-id');
        if (!id) continue;
        const label = (node.getAttribute('aria-label') || node.textContent || '').trim();
        tiles.push({
          id: `zoom:${id}`,
          name: label.split(',')[0].split('\n')[0].trim().slice(0, 80) || undefined,
          muted: /\bmuted\b/i.test(label) ? true : undefined,
        });
      }
    }
    if (tiles.length) continue;
    // The current build: one `.participants-li` per person, label-only.
    for (const row of doc.querySelectorAll('.participants-li[aria-label]')) {
      const person = zoomParticipantFromLabel(row.getAttribute('aria-label'));
      if (!person) continue;
      tiles.push({
        id: `zoom-name:${person.name.toLowerCase()}`,
        name: person.name,
        isSelf: person.isSelf,
        muted: person.muted,
      });
    }
  }
  return tiles;
}

function readTeamsTiles() {
  // Teams marks the tiles with its own test ids: `myself-video` is your own
  // tile, and each other person's is a menu item whose label ends "Context
  // menu is available". It also says outright who is talking: the ring around
  // another person's tile carries `data-is-speaking="true"` while they talk.
  // Your own tile has no ring, and the microphone already covers your voice.
  const tiles = [];
  const self = document.querySelector('[data-tid="myself-video"][aria-label]');
  const selfPerson = self && teamsParticipantFromLabel(self.getAttribute('aria-label'));
  if (selfPerson) {
    tiles.push({ id: teamsParticipantID(selfPerson.name), name: selfPerson.name, isSelf: true, muted: selfPerson.muted });
  }
  for (const node of document.querySelectorAll('[role="menuitem"][data-tid][aria-label]')) {
    const person = teamsParticipantFromLabel(node.getAttribute('aria-label'));
    if (!person || person.isSelf) continue;
    const id = teamsParticipantID(person.name);
    if (tiles.some((tile) => tile.id === id)) continue;
    tiles.push({
      id,
      name: person.name,
      isSpeaking: !!node.querySelector('[data-is-speaking="true"]'),
    });
  }
  return tiles;
}

function readSlackTiles() {
  // A huddle's tiles are in the huddle's own window; Slack's main window shows
  // only a bar with the leave button, so its report has nobody in it. The
  // speaking mark is a class Slack names after what it means, the same one
  // the app reads from Slack's desktop app: it sits on a node that exists only
  // while that person holds the floor, and at most one tile has it.
  const tiles = [];
  for (const node of document.querySelectorAll(`[id^="huddle-grid-gridcell"]`)) {
    const person = slackParticipantFromTile(node.id, node.getAttribute('aria-label'));
    if (!person || tiles.some((tile) => tile.id === person.id)) continue;
    tiles.push({
      ...person,
      isSpeaking: !!node.querySelector('.p-huddle_peer_tile__overlay--active_speaker'),
    });
  }
  return tiles;
}

// Discord's voice panel, at the foot of the channel list, holds the call you
// are in: a Disconnect button and a link to its voice channel, which reads
// "Channel / Server". The panel stays while you open other channels, unlike
// the tab title and the call view, which follow whatever is open.
function discordVoicePanelLink() {
  // Started from the English Disconnect button, or from the connection status
  // whatever the language, and walked up inside the panel's section.
  const anchors = [
    ...document.querySelectorAll(`${DISCORD_PANEL_SECTION} button[aria-label="Disconnect"]`),
    ...document.querySelectorAll(DISCORD_PANEL_STATUS),
  ];
  for (const anchor of anchors) {
    const section = anchor.closest('section');
    for (let node = anchor.parentElement; node && node !== section; node = node.parentElement) {
      const link = node.querySelector('a[href^="/channels/"]');
      if (link) return link;
    }
  }
  return null;
}

function readDiscordTiles() {
  // Each person in the call has a row under the voice channel in the channel
  // list, labelled with their display name and their state, and the row
  // marks whoever is talking with a class Discord names after it
  // (usernameSpeaking_ plus a build suffix). Only the call view's tiles carry
  // a Discord user ID, in data-selenium-video-tile, with the display name on
  // the tile's picture, so a row takes its ID from the tile of the same name,
  // or from a picture the person uploaded, whose address names their account.
  // A row with neither, someone on a default picture while the call view is
  // closed, has no ID and is left out of that reading.
  const link = discordVoicePanelLink();
  const channel = link && discordChannelIDFromHref(link.getAttribute('href'));
  if (!channel) return [];
  const panelLines = (link.closest('section')?.innerText || '').split('\n').map((line) => line.trim());
  const idsByName = new Map();
  const selfIDs = new Set();
  // The call view shows tiles only for the voice channel it is open on.
  if (location.pathname.endsWith(`/${channel}`)) {
    for (const tile of document.querySelectorAll('[data-selenium-video-tile]')) {
      const id = tile.getAttribute('data-selenium-video-tile');
      const name = tile.querySelector('[class*="avatarWrapper_"][aria-label]')?.getAttribute('aria-label');
      if (!id || !name) continue;
      // Two people can share a display name. A name shown on two tiles names
      // neither, and those rows fall back to their pictures' addresses.
      const key = name.trim();
      idsByName.set(key, idsByName.has(key) && idsByName.get(key) !== id ? null : id);
      // The tile's own label carries the username, which the panel at the
      // foot of the list shows for the account signed in.
      const username = discordUsernameFromTileLabel(tile.getAttribute('aria-label')
        || tile.querySelector('[aria-label*=", "]')?.getAttribute('aria-label'));
      if (username && panelLines.includes(username)) selfIDs.add(id);
    }
  }
  const item = document.querySelector(`[data-list-item-id="channels___${channel}"]`)?.closest('li');
  const tiles = [];
  for (const row of item ? item.querySelectorAll('[class*="voiceUser_"]') : []) {
    const person = discordPersonFromLabel(row.querySelector('[role="button"][aria-label]')?.getAttribute('aria-label'));
    if (!person) continue;
    const avatar = row.querySelector('[class*="avatar"]');
    const id = idsByName.get(person.name) || discordUserIDFromAvatar(avatar && avatar.style.backgroundImage);
    if (!id || tiles.some((tile) => tile.id === id)) continue;
    tiles.push({
      id,
      name: person.name,
      muted: person.muted,
      isSelf: selfIDs.has(id),
      isSpeaking: !!row.querySelector('[class*="usernameSpeaking_"]'),
    });
  }
  return tiles;
}

// Teams, Slack and Discord say who is talking, so their tiles name the speaker
// directly. Guessing from a meter, as for Meet, would drop someone who talks
// without a pause: the flag does not change while they do.
function flaggedSpeaker(tiles) {
  const talking = tiles.filter((tile) => tile.isSpeaking);
  return talking.length === 1 ? talking[0].id : null;
}

// How to read each meeting site, keyed by its provider in meeting-sites.json.
// `documents` are where its UI lives: only Zoom draws its client in a frame,
// and walking Meet's frames would cost a scan per tick and find nothing.
// `tiles` reads the people on the call, and `speaker`, where a site says who
// is talking, names them from the tiles. A site with no entry reads the top
// document and reports no people, so it can be detected before anyone writes
// a reader for its roster.
const DEFAULT_READER = { documents: () => [document], tiles: () => [] };
// `inCall`, where present, finds the site's own leave control instead of
// relying on the capped scan of every control. `pageText: false` marks a site
// with no waiting room, whose text the state never reads: reading it forces a
// layout on a page that may stay open all day.
const SITE_READERS = {
  meet: { documents: () => [document], tiles: readMeetTiles },
  zoom: { documents: readDocuments, tiles: readZoomTiles },
  teams: {
    documents: () => [document],
    tiles: readTeamsTiles,
    speaker: flaggedSpeaker,
    stage: () => teamsStage(document),
  },
  slack: {
    documents: () => [document],
    tiles: readSlackTiles,
    speaker: flaggedSpeaker,
    // The huddle bar's leave button, in the huddle window and along the
    // bottom of the main window, and the conversation header's. Not finding
    // one is not final: these selectors have not been seen in every Slack
    // view, so the controls still decide then.
    inCall: () => (document.querySelector(
      '[data-qa="huddle_toolbar__leave_button"],[data-qa="huddle_channel_header_button__leave_button"]',
    ) ? true : undefined),
    pageText: false,
  },
  // Named by the voice panel's channel and server rather than the tab, whose
  // title is whichever channel is open, and in a call while that panel is.
  discord: {
    documents: () => [document],
    tiles: readDiscordTiles,
    speaker: flaggedSpeaker,
    title: () => discordVoicePanelLink()?.textContent.trim() || null,
    inCall: () => discordInCall(document),
    muted: () => discordMuteSwitchState([...document.querySelectorAll(`${DISCORD_PANELS} button[role="switch"]`)]
      .map((button) => ({ ariaChecked: button.getAttribute('aria-checked') }))),
    pageText: false,
  },
  // FaceTime on the web, for a guest joining from a link. Its Leave button is
  // there while the guest still waits to be let in, so the generic leave words
  // would read the waiting screen as a call; its own reader decides.
  facetime: {
    documents: () => [document],
    tiles: () => [],
    inCall: () => faceTimeInCall(document),
    pageText: false,
  },
};

function readTiles(reader) {
  // A page the extension does not control can throw from any of this. A tick
  // that reports no roster is a meeting named by voice alone; a tick that throws
  // reports no lifecycle either, and the app stops trusting the sensor.
  try {
    return reader.tiles();
  } catch {
    return [];
  }
}

// Whether the site's reader found its own leave control: true, false where it
// is sure there is no call, and undefined where it has no such reader, cannot
// tell, or threw, which leaves the decision to the controls.
function readInCall(reader) {
  if (!reader.inCall) return undefined;
  try {
    return reader.inCall();
  } catch {
    return undefined;
  }
}

<<<<<<< HEAD
// The signed-in person's mute state where a site's reader finds it itself.
function readMuted(reader) {
  if (!reader.muted) return undefined;
  try {
    return reader.muted();
=======
// The stage before a meeting a site's reader sees on its own page.
function readStage(reader) {
  if (!reader.stage) return undefined;
  try {
    return reader.stage() || undefined;
>>>>>>> 40b292d (Read Teams' join screen and lobby from their markers, and keep the accessibility flag off after a stop)
  } catch {
    return undefined;
  }
}

// The name the tab reports. A site's own reader throwing costs the name, not
// the tick, the same as for its tiles.
function readTitle(reader) {
  if (!reader.title) return document.title;
  try {
    return reader.title();
  } catch {
    return null;
  }
}

let previous = null;
let lastSentAt = 0;
const speaking = createSpeakingTracker();
const settler = createCallSettler();

function tick() {
  const provider = providerForURL(location.href);
  if (provider === 'unknown') return;
  const reader = Object.hasOwn(SITE_READERS, provider) ? SITE_READERS[provider] : DEFAULT_READER;
  const now = Date.now();
  const documents = reader.documents();
  const tiles = readTiles(reader);
  const snapshot = buildState({
    href: location.href,
    title: readTitle(reader),
    controls: controlsFromDocuments(documents),
    pageText: reader.pageText === false ? '' : pageTextFromDocuments(documents),
    tabId: null,
    now,
    people: tiles,
    activeSpeaker: reader.speaker ? reader.speaker(tiles) : speaking.update(tiles, now),
    inCall: readInCall(reader),
<<<<<<< HEAD
    muted: readMuted(reader),
=======
    stage: readStage(reader),
>>>>>>> 40b292d (Read Teams' join screen and lobby from their markers, and keep the accessibility flag off after a stop)
  });
  // A held reading is read again by the next poll.
  if (!settler.settle(previous, snapshot, now)) return;
  if (!shouldSend(previous, snapshot, lastSentAt, snapshot.sentAt)) return;
  previous = snapshot;
  lastSentAt = snapshot.sentAt;
  try {
    api.runtime.sendMessage(snapshot);
  } catch {
    // The background page is asleep or reloading; the next tick retries.
  }
}

setInterval(tick, POLL_MS);
// A page change ticks sooner than the poll, but at most once per window: a
// chat or a video page changes its DOM many times a second, and each tick
// scans its controls.
const OBSERVED_TICK_MS = 250;
let observedTickPending = false;
new MutationObserver(() => {
  if (observedTickPending) return;
  observedTickPending = true;
  setTimeout(() => {
    observedTickPending = false;
    tick();
  }, OBSERVED_TICK_MS);
}).observe(document.documentElement, {
  subtree: true,
  childList: true,
  attributes: true,
  attributeFilter: ['aria-label', 'aria-pressed', 'data-tooltip', 'data-is-speaking'],
});
tick();

window.addEventListener('pagehide', () => {
  try {
    api.runtime.sendMessage({ ...(previous || {}), type: 'state', state: 'ended', sentAt: Date.now() });
  } catch {
    // Nothing to do: the app treats a silent sensor as absent.
  }
});
