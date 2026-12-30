// Provider observation, kept free of DOM access so it can be tested directly.
//
// Everything here reads semantic signals: the URL shape and accessibility labels.
// No CSS class names, because providers change those constantly and a class-based
// selector breaks silently.

import { providerForURL, meetingIdForURL } from './sites.js';

export { providerForURL, meetingIdForURL };

// A control is described by the text a screen reader would announce for it.
const LEAVE_PATTERN = /leave call|end call|leave meeting|hang up|leave the meeting|leave huddle/;
// Zoom's web client labels its leave button with the bare word, in both the
// accessible label and the text.
const BARE_LEAVE_PATTERN = /^leave( leave)?$/;
// Zoom's waiting room shows the same bare Leave button, so that one counts only
// when the attendee's waiting text is absent. That check is narrower than
// WAITING_PATTERN: a host in a call sees "Waiting Room" in the participants
// panel, and that must not end their recording.
const ATTENDEE_WAITING_PATTERN = /waiting for the host|asking to be let in|host will let you in/;
// Meet's waiting screen already shows Leave call. Only the screen's own line,
// on a line by itself, marks it, so chat or captions in a real call that
// mention waiting do not hold the call back.
const WAITING_SCREEN_LINE = /^\s*(please wait until a meeting host brings you into the call|asking to be let in)\W*$/m;
const JOIN_PATTERN = /join now|ask to join|join meeting|join audio|switch here/;
const WAITING_PATTERN = /waiting for the host|asking to be let in|please wait|waiting room|let them know you.re here/;
// The screen after leaving a call, which keeps the meeting's title: Meet's
// "You left the meeting" offers to rejoin.
const REJOIN_PATTERN = /^(rejoin\s*)+$/;
const MUTE_ON_PATTERN = /turn on microphone|unmute/;
const MUTE_OFF_PATTERN = /turn off microphone|^mute/;

/// The controls a screen reader would find, across every document given.
///
/// Zoom draws its whole client, the leave button included, inside a same-origin
/// frame, so the top document alone shows a call as a page with no controls.
export function controlsFromDocuments(documents, limit = 200) {
  const controls = [];
  for (const doc of documents) {
    for (const node of doc.querySelectorAll('button,[role="button"]')) {
      controls.push({
        ariaLabel: node.getAttribute('aria-label'),
        tooltip: node.getAttribute('data-tooltip'),
        text: (node.textContent || '').slice(0, 80),
        ariaPressed: node.getAttribute('aria-pressed'),
        ariaChecked: node.getAttribute('aria-checked'),
      });
      if (controls.length >= limit) return controls;
    }
  }
  return controls;
}

/// The visible text of every document given, top first, cut to what the
/// waiting-room check reads. Zoom's waiting room text lives in its frame.
export function pageTextFromDocuments(documents, limit = 4000) {
  return documents
    .map((doc) => (doc.body && doc.body.innerText) || '')
    .filter(Boolean)
    .join('\n')
    .slice(0, limit);
}

export function labelFor(control) {
  return [control.ariaLabel, control.tooltip, control.text]
    .filter(Boolean)
    .join(' ')
    .toLowerCase()
    .slice(0, 120);
}

/// Derives lifecycle state from the controls a page is currently showing.
///
/// The presence of a leave control is the discriminator between a prejoin screen
/// and an active call. Nothing native can tell those apart: four minutes spanning
/// prejoin, join and leave produced no observable system change at all.
export function stateFromControls(controls, pageText = '') {
  const labels = controls.map(labelFor);
  const text = pageText.toLowerCase().slice(0, 4000);
  if (labels.some((label) => LEAVE_PATTERN.test(label))) {
    return WAITING_SCREEN_LINE.test(text) ? 'waiting' : 'in_call';
  }
  if (labels.some((label) => BARE_LEAVE_PATTERN.test(label))) {
    return ATTENDEE_WAITING_PATTERN.test(text) ? 'waiting' : 'in_call';
  }
  if (labels.some((label) => REJOIN_PATTERN.test(label))) return 'ended';
  if (WAITING_PATTERN.test(text)) return 'waiting';
  if (labels.some((label) => JOIN_PATTERN.test(label))) return 'prejoin';
  return 'browsing';
}

export function mutedFromControls(controls) {
  for (const control of controls) {
    const label = labelFor(control);
    if (!/microphone|mute/.test(label)) continue;
    // Discord's mute is a switch that keeps the label "Mute" and says whether
    // it is on through aria-checked.
    if (label === 'mute' && (control.ariaChecked === 'true' || control.ariaChecked === 'false')) {
      return control.ariaChecked === 'true';
    }
    if (MUTE_ON_PATTERN.test(label)) return true;
    if (MUTE_OFF_PATTERN.test(label)) return false;
    if (control.ariaPressed === 'true') return true;
    if (control.ariaPressed === 'false') return false;
  }
  return null;
}

// A meeting URL can carry a passcode in its fragment, and a page controls its own
// title, so both are trimmed before anything is relayed or written to disk.
function scrubURL(href) {
  try {
    const url = new URL(href);
    return `${url.origin}${url.pathname}`.slice(0, 512);
  } catch {
    return null;
  }
}

/// Collapses raw tiles into one entry per person.
///
/// A tile with no identifier is dropped rather than given a placeholder. The
/// identifier is what ties a person to a voice downstream, so inventing one puts
/// a name on somebody else's words, which is worse than leaving the cluster
/// blank for a human to fill in.
///
/// The same person appears more than once, in the grid and again in the people
/// panel, and a name can render a beat after the tile does. So entries merge and
/// a real name always beats a missing one.
export function rosterFromTiles(tiles) {
  const byID = new Map();
  for (const tile of tiles || []) {
    const id = tile && typeof tile.id === 'string' ? tile.id.trim() : '';
    if (!id) continue;
    const name = tile.name ? String(tile.name).trim().slice(0, 80) : '';
    const existing = byID.get(id);
    if (existing) {
      if (!existing.name && name) existing.name = name;
      if (tile.isSelf) existing.isSelf = true;
      if (typeof tile.muted === 'boolean') existing.muted = tile.muted;
      continue;
    }
    byID.set(id, {
      id: id.slice(0, 200),
      name: name || undefined,
      isSelf: !!tile.isSelf,
      muted: typeof tile.muted === 'boolean' ? tile.muted : undefined,
    });
  }
  return [...byID.values()].slice(0, 50);
}

// Text Meet renders inside a participant row that is a control rather than a
// person. A people-panel row concatenates all of it onto the name with no
// separator, so the name is whatever comes before the first of these.
// Meet also appends microphone controls directly to the name in a panel row.
const MEET_MIC_CONTROL = /Mute this participant['’]s microphone|You can['’]t turn on the mic here/i;
const MEET_TILE_CHROME = [
  'Meeting host', 'More actions', 'More options', 'Remove from meeting',
  'Deny entry', 'Admit', 'Visitor', 'Presenting', 'is presenting',
  'Pin to screen', "You can't remotely mute", 'Mute for everyone',
];
// Control text that is only control text where it is glued straight onto the
// name. `Presentation` arrives that way on a recording here, and it is also an
// ordinary word: matched anywhere it turns `Q3 Presentation Host` into `Q3` and
// `Presentation Room 3` into nothing, and Meet rooms are named like that. A
// space in front of it means somebody typed it.
const MEET_TILE_GLUED_CHROME = ['Presentation'];
// A control whose label is built around the person's name rather than appended
// to it, so there is no run to cut back to. Measured on a Meet call of 10
// September 2026: a tile read `Pin Bryn Callister to your main screen` and the
// whole string became a participant's name, which is what the roster then
// offered to put on a voice.
//
// The line is refused whole rather than mined for the name in the middle.
// Reading it out would mean knowing every phrasing Google uses and in which
// language, and a name this drops shows as `Speaker 3` and asks to be
// corrected, where a wrong one does not.
//
// The first is the string measured. The second is its paired control and has
// not been seen on a recording here. A pattern that never matches costs
// nothing, and a display name of that shape is not a display name.
const MEET_TILE_CONTROL_LINE = [
  /^Pin .+ to your main screen$/i,
  /^Unpin .+ from your main screen$/i,
  // Tile button labels and a notice rendered on their own line above the
  // name. Each arrived as somebody's whole name on a Meet call between 25
  // November and 9 December 2026, except `Backgrounds and effects`, which the
  // text fallback returned on a live probe that day. `meetParticipantName` reads the
  // name from where Meet marks it and only reaches this list when that mark is
  // missing, so these are a backstop rather than the fix.
  /^Reframe$/i,
  /^Backgrounds and effects$/i,
  /^Zoom in$/i,
  /^Zoom out$/i,
  /^Others might still see your full video\.?$/i,
];
// Material icon ligatures render as their own text inside the row, glued onto
// the name with no separator. Matched as whole known tokens rather than by
// pattern: a pattern for "a lowercase run containing an underscore" starts at
// the run, and the run begins inside the name, so `Bryn Callistermore_vert` cut
// back to `Bryn C`. A ligature this list does not know leaves the name
// uncut, which is the safe direction.
const MEET_TILE_LIGATURE = [
  'domain_disabled', 'more_vert', 'more_horiz', 'push_pin', 'present_to_all',
  'mic_off', 'mic_none', 'videocam_off', 'devices', 'volume_up',
  'do_not_disturb_on', 'visibility_off', 'keep_outline', 'frame_person',
  'warning_amber',
];
// Ligatures whose text is an ordinary word, so they are only ever read as one
// where the shape says so: glued to the front of a name, with the name's first
// capital right behind. `keep` is the filled pin beside `keep_outline` and a
// recording here holds `keepBryn CallisterPresentation`. Looking for it anywhere
// in a line would take the name off somebody called `keeper`.
const MEET_TILE_LIGATURE_PREFIX = [...MEET_TILE_LIGATURE, 'keep'];
// And on its own it is a line of pure icon, which the underscore test above
// cannot see because there is no underscore in it.
const MEET_TILE_LIGATURE_LINE = ['keep'];
// A line that is one snake_case token and nothing else. Every Material and
// Google Symbols name has this shape, and a person's display name does not, so
// a line like this is an icon whether or not the list above knows it yet.
//
// Whole lines only. The same test run across a line cuts real names apart:
// `Bryn Callistermore_vert` starts its lowercase run inside `Callister`, which is
// what the list above exists to avoid.
//
// The cost is a display name that really is a lowercase handle, `john_doe`,
// read as an icon and dropped. That direction is the cheap one: a dropped name
// renders as `Speaker 3` and asks to be corrected, and a wrong one gets
// enrolled against somebody's voice.
const MEET_ICON_LINE = /^[a-z][a-z0-9]*(?:_[a-z0-9]+)+$/;

/// Whether a whole line is an icon rather than anything a person typed.
function isIconLine(text) {
  return MEET_ICON_LINE.test(text) || MEET_TILE_LIGATURE_LINE.includes(text);
}

/// The name out of one line of a Meet participant row, or undefined where the
/// line is control text all the way through.
function meetLineName(raw) {
  const line = String(raw ?? '').trim();
  if (!line) return undefined;
  if (isIconLine(line)) return undefined;
  // A ligature glued to the front of the name, which cutting at the first
  // marker would answer with an empty string: a tile on a recording here reads
  // one, and the name behind it is recoverable. Exact case and an upper-case
  // letter behind it, which is what the concatenation looks like and what a
  // person called `Keeper` does not.
  let head = line;
  for (const ligature of MEET_TILE_LIGATURE_PREFIX) {
    if (head.startsWith(ligature) && /^\p{Lu}/u.test(head.slice(ligature.length))) {
      head = head.slice(ligature.length);
      break;
    }
  }
  // Tested after the strip as well as before it. A pin glued to the front of a
  // pin control left the whole control standing as a name.
  if (MEET_TILE_CONTROL_LINE.some((pattern) => pattern.test(head))) return undefined;
  let cut = MEET_MIC_CONTROL.exec(head)?.index ?? head.length;
  for (const marker of [...MEET_TILE_CHROME, ...MEET_TILE_LIGATURE]) {
    const at = head.indexOf(marker);
    if (at >= 0 && at < cut) cut = at;
  }
  for (const marker of MEET_TILE_GLUED_CHROME) {
    const at = head.indexOf(marker);
    if (at > 0 && at < cut && !/\s/.test(head[at - 1])) cut = at;
  }
  // A cut lands mid-phrase often enough that the punctuation leading into it
  // survives: "Bob (Presenting)" would otherwise read "Bob (".
  const name = head.slice(0, cut).replace(/[\s([{,\-\u2013\u2014]+$/, '').trim();
  // A trailing icon can hide a button label until the cut above.
  if (cut < head.length && MEET_TILE_CONTROL_LINE.some((pattern) => pattern.test(name))) return undefined;
  return name ? name.slice(0, 80) : undefined;
}

/// The person's name out of a Meet participant row.
///
/// Panel rows put the name and the controls on one line: measured on a real
/// call, one read `Bryn CallisterMeeting hostdevicesYou can't remotely mute
/// Bryn Callister's microphone` on a single line, and taking that line whole put
/// the entire run into the roster, truncated mid-word at the 80-character cap.
/// The roster is what names a voice, so that string became a speaker's name.
///
/// Grid tiles put them on separate lines, and not always in that order. This
/// used to read the first line and stop, on the assumption that a tile leads
/// with its name. Measured on a real call on 3 September 2026, four tiles led
/// with the pin control instead and read `keep_outline` on line one with the
/// name below, and a fifth read `frame_person`. Every one of those four
/// arrived under the same name, so four voices merged into one speaker.
///
/// So every line is read, and the first one carrying anything but control text
/// wins. A line that survives nothing is skipped rather than ending the search,
/// which is also how a leading blank line stops costing the tile its name.
///
/// Both row kinds are read on purpose. A name can render in the panel a beat
/// before the grid tile has one, and `rosterFromTiles` merges them, so dropping
/// panel rows would lose names rather than fix them.
///
/// This reads the whole text of a row and filters out what it recognises, so a
/// label Meet adds later gets through. The content script uses it only where
/// `meetParticipantName` finds neither of Meet's name marks.
///
/// Undefined rather than a placeholder where nothing survives the cut. An
/// unnamed sensor key renders through the fallback and waits for a person; a
/// wrong one does not ask to be corrected.
export function meetTileName(raw) {
  for (const line of String(raw ?? '').split('\n')) {
    const name = meetLineName(line);
    if (name) return name;
  }
  return undefined;
}

/// The person's name from where Meet marks it, or undefined where neither mark
/// gives one and the caller falls back to `meetTileName` on the row's text.
///
/// Measured on a live call on 9 December 2026:
/// - A people-panel row is `role="listitem"` and carries the name alone as its
///   `aria-label`, which is what a screen reader announces for the row.
/// - A grid tile renders the name in a `notranslate` element, since Chrome must
///   not translate a person's name. Icon ligatures carry the same class but sit
///   under `aria-hidden`, and button labels sit inside a button or tooltip, so
///   the content script passes only the `notranslate` text outside those.
///
/// Text filtering kept missing labels Meet added to its tiles (`Reframe`,
/// `Zoom in`, `Mute this participant's microphone`), and each became somebody's
/// name. Button labels are never in either place above, so a new one cannot
/// win here. A tooltip holding the name itself sits beside the name element,
/// which is why tooltips are excluded rather than their text being subtracted.
///
/// Each candidate still goes through the line filter, so a mark that moves onto
/// an icon or a control yields nothing rather than a wrong name.
export function meetParticipantName({ rowLabel, nameTexts } = {}) {
  const fromLabel = meetLineName(rowLabel);
  if (fromLabel) return fromLabel;
  for (const text of nameTexts || []) {
    const name = meetTileName(text);
    if (name) return name;
  }
  return undefined;
}

/// One entry per participant, from the several nodes Meet renders for each.
///
/// The grid tile and the people-panel row carry the same
/// `data-participant-id`, which `rosterFromTiles` relies on to merge a name
/// that reached one before the other. The floor cannot be decided from them
/// unmerged: two entries under one id write that id's meter twice per tick with
/// two different strings, so every participant registers a change on every
/// tick whether or not anyone is speaking, and the floor goes to whichever id
/// was seen first for the rest of the call. That is the 863-second turn.
///
/// The metered node wins the meter, because a panel row has none and its churn
/// is layout.
export function collapseMeetTiles(tiles) {
  const byID = new Map();
  for (const tile of tiles || []) {
    if (!tile || !tile.id) continue;
    const existing = byID.get(tile.id);
    if (!existing) {
      byID.set(tile.id, { ...tile });
      continue;
    }
    if (!existing.name && tile.name) existing.name = tile.name;
    if (tile.isSelf) existing.isSelf = true;
    if (typeof tile.muted === 'boolean') existing.muted = tile.muted;
    if (tile.hasMeter && !existing.hasMeter) {
      existing.hasMeter = true;
      existing.meter = tile.meter;
    }
  }
  return [...byID.values()];
}

/// Decides who holds the floor from a per-participant level meter.
///
/// Meet animates a meter inside each participant's tile while that person is
/// audible and lets it settle when they stop, measured at about 50 ms from the
/// start of speech. Reading the animation rather than a class name is the point:
/// the class names are obfuscated and rotate, but a meter that keeps changing is
/// a meter with audio behind it whatever its classes are called.
///
/// The hold has to outlast the gap between reads, or it does nothing at all.
/// Reads are 500 ms apart, so a 400 ms hold expired before the next one could
/// ever renew it: every turn collapsed to a single read, no turn reached the six
/// seconds that make somebody a speaker, and Meet named nobody. It also has to
/// outlast a natural pause inside a sentence, which is the same order as Slack's
/// own release of about 1.5 s.
/// Two rules keep a moving string from being read as a voice.
///
/// Only a tile carrying a real meter can hold the floor, and only while some
/// tile does. A people-panel row has no meter, so what changes under it is
/// layout; without this it competed for the floor on equal terms. When no tile
/// anywhere has one the meter element has been renamed, and every tile falls
/// back to its class string exactly as before.
///
/// And a tie among those candidates names nobody. The comparison used to be
/// `at > mostRecent`, which is strict, so tiles that changed in the same tick
/// were settled by which was seen first. With every tile falling back to its
/// whole class string that was every tick, and one participant held the floor
/// for fourteen straight minutes. A tick where they all moved says nothing
/// about who is talking, and saying nothing is the honest answer.
///
/// The tie rule is scoped to candidates for the same reason the fallback
/// exists. Applied when no tile has a meter it would return nothing on every
/// tick, and `SensorTimelineBuilder` closes a turn on every nothing, so a
/// renamed meter element would produce zero turns and name nobody for a whole
/// call. That is the failure the hold below already records having shipped.
export function createSpeakingTracker({ holdMs = 1_500 } = {}) {
  const lastMeter = new Map();
  const lastChange = new Map();
  // The last tick that named somebody without ambiguity, so a moment of
  // crosstalk does not read as silence.
  let held = null;
  let heldAt = -Infinity;
  return {
    update(tiles, now) {
      const present = collapseMeetTiles(tiles);
      const metered = present.filter((tile) => tile && tile.id && tile.hasMeter);
      // The candidates this tick, and whether they were chosen by meter or by
      // there being no meter to choose on.
      const scoped = metered.length > 0;
      const candidates = new Set((scoped ? metered : present)
        .filter((tile) => tile && tile.id)
        .map((tile) => tile.id));

      for (const tile of present) {
        if (!tile || !tile.id) continue;
        const meter = String(tile.meter ?? '');
        if (lastMeter.has(tile.id) && lastMeter.get(tile.id) !== meter) {
          lastChange.set(tile.id, now);
        }
        lastMeter.set(tile.id, meter);
      }
      // Only the change clock is evicted, so a tile that stops being a
      // candidate cannot win the floor on the strength of a change made while
      // it was not one. `lastMeter` is kept: dropping the baseline too means
      // the tile's next change goes unseen, which costs a speaker an extra
      // tick every time their meter node flickers.
      for (const id of [...lastChange.keys()]) {
        if (!candidates.has(id)) lastChange.delete(id);
      }

      const live = [...lastChange.entries()].filter(([, at]) => now - at <= holdMs);
      // Every meter has settled, so nobody is talking. This is the hold
      // expiring, and it is the only path that ends a turn on purpose.
      if (live.length === 0) return null;

      const newest = live.reduce((best, [, at]) => Math.max(best, at), -Infinity);
      const movers = live.filter(([, at]) => at === newest);
      if (movers.length === 1 || !scoped) {
        // Not scoped means no tile anywhere has a meter, so every tile is
        // reporting its subtree's churn and ties are the norm. Refusing to
        // answer there would close every turn and name nobody for a whole
        // call, which is the failure the hold above records having shipped.
        held = movers[0][0];
        heldAt = newest;
        return held;
      }
      // Several candidates moved at once, which says nothing about who is
      // talking. The last tick that did say still stands, while it is inside
      // the hold: answering null instead suppressed the floor for the full
      // 1.5 s and split a turn one moment of crosstalk should not have. Where
      // nothing has ever said, as when a stuck reader ties on every tick from
      // the first, there is nothing to stand and the answer is nobody.
      return held !== null && now - heldAt <= holdMs ? held : null;
    },
  };
}

/// Reads one participants-panel row out of Zoom's accessible label.
///
/// Measured on the web client (PWA 7.1.0), a row reads
/// `Marlow Fenn (Host, me),computer audio muted,video off`. The label is the
/// whole surface: the row's DOM id is a list position, and no element in the
/// document carries a participant identifier. The parenthesised role list ends
/// in `me` on the local user's own row, and the audio clause tracks the mute
/// switch, nothing else: the active-speaker highlight is painted into canvas,
/// so Zoom has no speaking signal to read.
export function zoomParticipantFromLabel(label) {
  const text = String(label || '').trim();
  if (!text) return null;
  const audio = text.match(/computer audio (muted|unmuted)/i);
  // Someone who joined without audio has "no audio connected" where the
  // computer-audio clause would be, and nothing to say about muting.
  const status = text.search(/\s*,\s*(computer audio|no audio connected)/i);
  let namePart = status >= 0 ? text.slice(0, status) : text;
  namePart = namePart.trim();
  if (!namePart) return null;
  let isSelf = false;
  const roles = namePart.match(/\(([^)]*)\)\s*$/);
  if (roles) {
    isSelf = roles[1].split(',').some((role) => role.trim().toLowerCase() === 'me');
    namePart = namePart.slice(0, roles.index).trim();
  }
  if (!namePart) return null;
  return {
    name: namePart.slice(0, 80),
    isSelf,
    muted: audio ? audio[1].toLowerCase() === 'muted' : undefined,
  };
}

// What Teams appends to a name to say what kind of attendee it is.
const TEAMS_ATTENDEE_MARKERS = [' (Guest)', ' (Unverified)', ' (External)'];
// The name Teams shows for a participant it cannot name.
const TEAMS_PLACEHOLDER_NAMES = new Set(['Unknown user']);

/// Reads one Teams tile out of its accessible label.
///
/// Measured on Teams on the web (teams.live.com, December 2026), your own tile
/// reads `Myself video, Marlow Fenn, Unmuted, Has context menu` and everyone
/// else's `Marlow Fenn (Guest), Context menu is available`. Only your own label
/// carries the mute state. No element carries a participant identifier, so
/// people are keyed on the name, as the desktop app's are.
export function teamsParticipantFromLabel(label) {
  const parts = String(label || '').split(', ').map((part) => part.trim());
  let raw;
  let isSelf = false;
  let muted;
  if (parts.length >= 2 && parts[0] === 'Myself video') {
    raw = parts[1];
    isSelf = true;
    const rest = parts.slice(2);
    muted = rest.includes('Muted') ? true : rest.includes('Unmuted') ? false : undefined;
  } else if (parts.length >= 2 && parts[parts.length - 1] === 'Context menu is available') {
    raw = parts.slice(0, -1).join(', ');
  } else {
    return null;
  }
  let name = raw;
  for (const marker of TEAMS_ATTENDEE_MARKERS) {
    if (name.endsWith(marker)) name = name.slice(0, -marker.length);
  }
  name = name.trim();
  if (!name || TEAMS_PLACEHOLDER_NAMES.has(name)) return null;
  return { name: name.slice(0, 80), isSelf, muted };
}

// Slack's huddle tiles carry the account in their element id, the same id
// Slack's desktop app shows to accessibility, so one person reads the same in
// both: `huddle-grid-gridcell-self_U0…` for your own tile and
// `huddle-grid-gridcell-<session>_U0…` for anyone else's. See
// SlackHuddleTileParser in the app for what each part has been measured to be.
const SLACK_TILE_PREFIX = 'huddle-grid-gridcell';
const SLACK_TILE_DESCRIPTION = 'a11y_huddle_peer_tile_description';
// Accounts are `U`, bots `B`, Enterprise Grid accounts `W`. A tile drawn
// before its session resolves has `pending` where the account goes.
const SLACK_ACCOUNT = /^[UWB][A-Z0-9]{8,}$/;
const SLACK_PROFILE_LABEL = /^View (.+)'s profile$/;

/// One person from a Slack huddle tile's element id and label, or null for a
/// node that is not a person.
export function slackParticipantFromTile(identifier, label) {
  const id = String(identifier || '');
  if (!id.startsWith(SLACK_TILE_PREFIX) || id.includes(SLACK_TILE_DESCRIPTION)) return null;
  const account = id.split('_').pop();
  if (!SLACK_ACCOUNT.test(account)) return null;
  const named = SLACK_PROFILE_LABEL.exec(String(label || '').trim());
  return {
    id: account,
    name: named ? named[1].trim().slice(0, 80) : undefined,
    isSelf: id.includes('-self_'),
  };
}

/// The identifier a Teams participant gets, here and in the desktop app's
/// reading, which knows people only by name too.
export function teamsParticipantID(name) {
  return `teams-name:${String(name).toLowerCase()}`;
}

/// The stage before a Teams meeting a page shows, from the test ids Teams puts
/// on its join screen and lobby, or null. The whole Teams app runs at /v2/ and
/// a guest joins at /light-meetings/launch, so the address cannot say the page
/// is for one meeting, and these ids read the same in every language.
export function teamsStage(doc) {
  // Only a marker on show counts: one left in the page, hidden, after the
  // person is let in says nothing about the call.
  const shown = (selector) => {
    const element = doc.querySelector(selector);
    return !!element && element.getClientRects().length > 0;
  };
  if (shown('[data-tid="calling-lobby-screen"]')) return 'waiting';
  if (shown('[data-tid="calling-prejoin-screen"]')) return 'prejoin';
  return null;
}

/// Builds the message the native host relays to Pipit.
export function buildState({
  href, title, controls, pageText, tabId, now, participants, people, activeSpeaker, inCall, muted, stage,
}) {
  const roster = people && people.length ? rosterFromTiles(people) : null;
  const meetingId = (meetingIdForURL(href) || '').slice(0, 64) || null;
  // The script runs on every page of a provider's site, and Zoom's Workplace
  // home shows a join control on every visit. A prejoin or a waiting room is
  // a page for one meeting, and that meeting is in the address.
  // A site reader that finds the call itself says so directly, so a leave
  // control past the control scan's cap cannot end a recording mid-call. One
  // that is sure there is none is final too: the generic leave words match
  // anywhere in a button's text, such as a bot's "Hang up" button in a chat.
  // A reader that cannot tell returns undefined and leaves it to the controls.
  let state;
  if (inCall === true) state = 'in_call';
  // A site reader that sees its own join screen or lobby says so directly,
  // whatever leave control the page also shows and whatever its address.
  else if (stage) state = stage;
  else if (inCall === false) state = 'browsing';
  else state = stateFromControls(controls, pageText);
  if ((state === 'prejoin' || state === 'waiting') && !meetingId && !stage) state = 'browsing';
  return {
    type: 'state',
    provider: providerForURL(href),
    state,
    meetingId,
    url: scrubURL(href),
    title: title ? String(title).slice(0, 200) : null,
    // Set only by the page's own screen after a call (stateFromControls), not
    // by a page being unloaded, which also reports ended.
    leftCall: state === 'ended',
    // A site reader that finds the mute control itself says so directly.
    muted: typeof muted === 'boolean' ? muted : mutedFromControls(controls),
    participants: participants && participants.length
      ? participants.slice(0, 30).map((name) => String(name).slice(0, 80))
      : undefined,
    // Absent rather than empty when the page said nothing. An empty roster is a
    // claim that the room is empty, which the app would then act on.
    people: roster && roster.length ? roster : undefined,
    activeSpeaker: activeSpeaker || undefined,
    tabId,
    sentAt: now,
  };
}

/// The call's Leave button on FaceTime on the web. It is a `ui-button` whose
/// id names it in any language; the page has one per place the control is
/// drawn, all starting this way.
const FACETIME_LEAVE = '[role="button"][id^="callcontrols-leave-button"]';
const FACETIME_WAITING = /waiting to be let in/i;

/// Whether a FaceTime web page is in the call. The guest's Leave button
/// appears as they ask to join, while an alert toast says they are waiting,
/// so the page counts as joined only once that line is gone. The toast has
/// nothing but its text to tell it from other alerts, so the waiting check
/// reads English; in another language the waiting screen reads as a call. Two lookups and
/// no text read of the page, since the add-on reads it several times a second.
export function faceTimeInCall(doc) {
  if (!doc.querySelector(FACETIME_LEAVE)) return false;
  return ![...doc.querySelectorAll('[role="alert"]')]
    .some((toast) => FACETIME_WAITING.test(toast.textContent || ''));
}

/// Holds back a page's first reading of being in a call until it has held for
/// `settleMs`. Meet shows its Leave call button a moment before the line that
/// says the guest is still waiting, and Pipit starts recording on the first
/// in-call report, so a reading that lasts a fraction of a second would record
/// the waiting room. `settle` returns the snapshot to consider sending, or
/// null while a new in-call reading is still settling.
export function createCallSettler({ settleMs = 1_000 } = {}) {
  let pendingSince = null;
  return {
    settle(previous, next, now) {
      if (next.state !== 'in_call' || (previous && previous.state === 'in_call')) {
        pendingSince = null;
        return next;
      }
      if (pendingSince === null) pendingSince = now;
      if (now - pendingSince < settleMs) return null;
      pendingSince = null;
      return next;
    },
  };
}

/// True when two snapshots differ in a way Pipit cares about. Suppresses the
/// chatter a 500 ms poll would otherwise produce.
export function isMeaningfulChange(previous, next) {
  if (!previous) return true;
  const keys = [
    'provider', 'state', 'meetingId', 'url', 'title', 'muted', 'otherAudibleTabs',
    // The floor moving is the whole point of the roster, and a 4 s heartbeat
    // would round a short turn away entirely.
    'activeSpeaker',
  ];
  if (keys.some((key) => previous[key] !== next[key])) return true;
  return (previous.people || []).length !== (next.people || []).length;
}

/// How long a tab may stay silent before the app stops counting it as reporting.
/// The app drops an entry after 10 s, so this leaves room for a missed message.
export const HEARTBEAT_MS = 4000;

/// True when the snapshot should be sent: either it changed, or the last message
/// is old enough that the app would otherwise consider this tab silent. A call
/// that sits in one state for an hour still reports throughout it.
export function shouldSend(previous, next, lastSentAt, now) {
  if (isMeaningfulChange(previous, next)) return true;
  return !lastSentAt || now - lastSentAt >= HEARTBEAT_MS;
}

// Discord labels a person in a voice channel's list by their display name,
// followed by their state when they have one: "Avery Example, Muted".
const DISCORD_SILENT_STATES = /^(muted|deafened|server muted|server deafened)$/i;

/// A person from a Discord voice row's label, or null for an empty one.
///
/// Everything after the first comma is state, which drops anything after a
/// comma in a display name itself; Discord's own label gives no way to tell
/// the two apart.
export function discordPersonFromLabel(label) {
  const parts = String(label || '').split(', ').map((part) => part.trim());
  const name = parts[0].slice(0, 80);
  if (!name) return null;
  const states = parts.slice(1);
  // The states are words in Discord's language. Words this cannot read, in
  // another language, leave the mute state unknown rather than unmuted.
  let muted;
  if (states.some((state) => DISCORD_SILENT_STATES.test(state))) muted = true;
  else if (states.every((state) => DISCORD_OTHER_STATES.test(state))) muted = false;
  return { name, muted };
}

// States Discord shows that say nothing about the microphone.
const DISCORD_OTHER_STATES = /^(video|streaming|live|priority speaker)$/i;

/// The username in a Discord call tile's label, "Call tile, avery4335": the
/// part after the last comma, which is the username in any language.
export function discordUsernameFromTileLabel(label) {
  const text = String(label || '');
  const comma = text.lastIndexOf(', ');
  if (comma < 0) return null;
  return text.slice(comma + 2).trim() || null;
}

/// Whether the signed-in person is muted, from the panel's switches. Mute and
/// Deafen are the last two, in that order and in any language, so another
/// switch added above them leaves the reading alone; each says whether it is
/// on through aria-checked.
export function discordMuteSwitchState(switches) {
  const mute = switches.length >= 2 ? switches[switches.length - 2] : null;
  const state = mute && mute.ariaChecked;
  return state === 'true' ? true : state === 'false' ? false : null;
}

const DISCORD_AVATAR_USER = /cdn\.discordapp\.com\/avatars\/(\d{15,22})\//;

/// The user a Discord avatar belongs to, from its picture's address. Only a
/// picture the person uploaded carries their account; the default ones are
/// shared assets that name nobody.
export function discordUserIDFromAvatar(backgroundOrURL) {
  const match = DISCORD_AVATAR_USER.exec(String(backgroundOrURL || ''));
  return match ? match[1] : null;
}

/// The channel a Discord link points at: the last number in
/// `/channels/<server or @me>/<channel>`.
export function discordChannelIDFromHref(href) {
  const match = /^\/channels\/(?:\d+|@me)\/(\d+)/.exec(String(href || ''));
  return match ? match[1] : null;
}

/// The section at the foot of Discord's channel list that holds the voice
/// panel and the account panel, by its accessible name on a live page.
export const DISCORD_PANEL_SECTION = 'section[aria-label="User status and settings"]';

/// Whether Discord's voice panel shows you connected: its bare Disconnect
/// button, in the section at the foot of the channel list. A direct-message
/// call or a Stage channel may show the panel without a link to a server
/// channel, so the button alone is the call; the link only names it. Scoped to
/// that section, because a Disconnect button elsewhere, such as one unlinking
/// an account in Settings, is not a call.
export function discordInCall(doc) {
  return doc.querySelector(`${DISCORD_PANEL_SECTION} button[aria-label="Disconnect"]`) !== null
    || doc.querySelector(DISCORD_PANEL_STATUS) !== null;
}

/// The voice panel's connection status, found by the class names Discord
/// builds the panel with (a prefix and a build suffix) rather than by its
/// English labels, so a call is found with Discord set to any language. The
/// status exists only while you are connected, and sits in the same section.
export const DISCORD_PANELS = 'section[class*="panels_"]';
export const DISCORD_PANEL_STATUS = `${DISCORD_PANELS} [class*="rtcConnectionStatus"]`;
