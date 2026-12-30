import test from 'node:test';
import assert from 'node:assert/strict';
import {
  providerForURL,
  meetingIdForURL,
  stateFromControls,
  mutedFromControls,
  buildState,
  isMeaningfulChange,
  shouldSend,
  HEARTBEAT_MS,
  rosterFromTiles,
  zoomParticipantFromLabel,
  teamsParticipantFromLabel,
  teamsParticipantID,
  slackParticipantFromTile,
  discordPersonFromLabel,
  discordUsernameFromTileLabel,
  discordMuteSwitchState,
  discordUserIDFromAvatar,
  discordChannelIDFromHref,
  discordInCall,
  teamsStage,
  createSpeakingTracker,
  createCallSettler,
  faceTimeInCall,
  meetTileName,
  meetParticipantName,
  controlsFromDocuments,
  pageTextFromDocuments,
} from '../shared/provider.js';
import { relayEnvelope, helloMessage, SENSOR_PROTOCOL } from '../shared/relay.js';

const leaveControl = { ariaLabel: 'Leave call' };
const joinControl = { ariaLabel: 'Join now' };
const micOn = { ariaLabel: 'Turn off microphone' };
const micOff = { ariaLabel: 'Turn on microphone' };

test('recognises Meet, Zoom and Teams URLs', () => {
  assert.equal(providerForURL('https://meet.google.com/jfp-btbt-owm'), 'meet');
  assert.equal(providerForURL('https://app.zoom.us/wc/81771591841/join'), 'zoom');
  assert.equal(providerForURL('https://teams.live.com/v2/'), 'teams');
  assert.equal(providerForURL('https://teams.microsoft.com/v2/'), 'teams');
  assert.equal(providerForURL('https://teams.cloud.microsoft/'), 'teams');
  assert.equal(providerForURL('https://example.com'), 'unknown');
  assert.equal(providerForURL('not a url'), 'unknown');
});

test('reads the meeting identifier out of the URL', () => {
  assert.equal(meetingIdForURL('https://meet.google.com/jfp-btbt-owm'), 'jfp-btbt-owm');
  assert.equal(meetingIdForURL('https://meet.google.com/'), null);
  // Zoom's numeric ID lives only in the URL; the window title carries the name.
  assert.equal(meetingIdForURL('https://app.zoom.us/wc/81771591841/join'), '81771591841');
  assert.equal(meetingIdForURL('https://us02web.zoom.us/j/81771591841?pwd=x'), '81771591841');
  // A Teams link carries the meeting's number; the app itself runs at /v2/.
  assert.equal(meetingIdForURL('https://teams.live.com/meet/93383808163391?p=x'), '93383808163391');
  assert.equal(meetingIdForURL('https://teams.live.com/v2/'), null);
});

test('a Teams tile label yields the name, and your own tile yourself and your mute state', () => {
  assert.deepEqual(
    teamsParticipantFromLabel('Myself video, Marlow Fenn, Unmuted, Has context menu'),
    { name: 'Marlow Fenn', isSelf: true, muted: false },
  );
  assert.deepEqual(
    teamsParticipantFromLabel('Myself video, Marlow Fenn, Muted, Has context menu'),
    { name: 'Marlow Fenn', isSelf: true, muted: true },
  );
  assert.deepEqual(
    teamsParticipantFromLabel('Rowan Placeholder (Guest), Context menu is available'),
    { name: 'Rowan Placeholder', isSelf: false, muted: undefined },
  );
  // A name with a comma in it keeps it.
  assert.deepEqual(
    teamsParticipantFromLabel('Placeholder, Rowan, Context menu is available'),
    { name: 'Placeholder, Rowan', isSelf: false, muted: undefined },
  );
});

test('a Teams placeholder or an unrelated menu item is nobody', () => {
  assert.equal(teamsParticipantFromLabel('Unknown user, Context menu is available'), null);
  assert.equal(teamsParticipantFromLabel('More options'), null);
  assert.equal(teamsParticipantFromLabel(''), null);
});

test('a Teams participant is keyed on the name, as the desktop app keys them', () => {
  assert.equal(teamsParticipantID('Rowan Placeholder'), 'teams-name:rowan placeholder');
});

test('Teams\' bare Leave button is a call, and its join screen is not', () => {
  const leave = { ariaLabel: 'Leave', text: 'Leave' };
  assert.equal(stateFromControls([leave, { ariaLabel: 'Mute mic' }]), 'in_call');
  assert.equal(stateFromControls([{ ariaLabel: 'Join now', text: 'Join now' }]), 'prejoin');
  assert.equal(mutedFromControls([{ ariaLabel: 'Unmute mic' }]), true);
  assert.equal(mutedFromControls([{ ariaLabel: 'Mute mic' }]), false);
});

test('a leave control is what separates prejoin from an active call', () => {
  assert.equal(stateFromControls([joinControl]), 'prejoin');
  assert.equal(stateFromControls([leaveControl, micOn]), 'in_call');
  assert.equal(stateFromControls([]), 'browsing');
  // A leave control wins even when a join control is still in the DOM.
  assert.equal(stateFromControls([joinControl, leaveControl]), 'in_call');
});

test('a waiting room is reported as waiting, not as a call', () => {
  assert.equal(
    stateFromControls([], 'Asking to be let in. Waiting for the host to admit you.'),
    'waiting',
  );
});

test('Meet\'s waiting screen is waiting even though it shows Leave call', () => {
  // A signed-in guest who asks to join waits on a screen with the call's own
  // Leave call button under the waiting text.
  const waitingText = 'Please wait until a meeting host brings you into the call';
  assert.equal(stateFromControls([leaveControl], waitingText), 'waiting');
  assert.equal(stateFromControls([leaveControl], 'Asking to be let in…'), 'waiting');
  // A host in a call sees guests waiting, which must not end their recording.
  assert.equal(stateFromControls([leaveControl], '1 guest waiting Someone wants to join this call'), 'in_call');
  // Chat or captions in a real call can mention waiting; only the waiting
  // screen's own line counts.
  assert.equal(stateFromControls([leaveControl], 'Chat\nI was waiting for the host too\nplease wait until a meeting host brings you into the call, he said'), 'in_call');
});

test('mute state comes from the inverted control label', () => {
  assert.equal(mutedFromControls([micOn]), false);
  assert.equal(mutedFromControls([micOff]), true);
  assert.equal(mutedFromControls([leaveControl]), null);
  assert.equal(mutedFromControls([{ ariaLabel: 'microphone', ariaPressed: 'true' }]), true);
});

test('builds the message the app consumes', () => {
  const message = buildState({
    href: 'https://meet.google.com/jfp-btbt-owm?authuser=0',
    title: 'Meet - jfp-btbt-owm',
    controls: [leaveControl, micOn],
    pageText: '',
    tabId: 7,
    now: 1787070000000,
  });
  assert.equal(message.type, 'state');
  assert.equal(message.provider, 'meet');
  assert.equal(message.state, 'in_call');
  assert.equal(message.meetingId, 'jfp-btbt-owm');
  assert.equal(message.url, 'https://meet.google.com/jfp-btbt-owm');
  assert.equal(message.muted, false);
  assert.equal(message.tabId, 7);
});

test('only meaningful changes are reported', () => {
  const base = { provider: 'meet', state: 'in_call', meetingId: 'a', url: 'u', title: 't', muted: false };
  assert.equal(isMeaningfulChange(null, base), true);
  assert.equal(isMeaningfulChange(base, { ...base }), false);
  assert.equal(isMeaningfulChange(base, { ...base, muted: true }), true);
  assert.equal(isMeaningfulChange(base, { ...base, state: 'ended' }), true);
  // A changing timestamp alone is not a change worth sending.
  assert.equal(isMeaningfulChange(base, { ...base, sentAt: 99 }), false);
});

// The built artefact is what actually loads in a browser, and a content script
// cannot be an ES module: an import statement makes the whole script fail
// silently and the sensor never runs.
test('the built content scripts carry no module syntax', async () => {
  const { execFileSync } = await import('node:child_process');
  const fs = await import('node:fs');
  const path = await import('node:path');
  const root = path.dirname(import.meta.dirname);
  execFileSync(path.join(root, 'build.sh'), { stdio: 'pipe' });

  for (const browser of ['firefox', 'chrome']) {
    const dir = path.join(root, 'dist', browser, 'shared');
    for (const file of ['provider.js', 'content.js', 'background.js']) {
      const source = fs.readFileSync(path.join(dir, file), 'utf8');
      assert.equal(/^\s*import\s/m.test(source), false, `${browser}/${file} still imports`);
      assert.equal(/^\s*export\s/m.test(source), false, `${browser}/${file} still exports`);
    }
    const manifest = JSON.parse(
      fs.readFileSync(path.join(root, 'dist', browser, 'manifest.json'), 'utf8'),
    );
    // provider.js has to load first: content.js calls into it.
    assert.deepEqual(manifest.content_scripts[0].js, ['shared/provider.js', 'shared/content.js']);
  }
});

test('the built provider still defines what the content script calls', async () => {
  const fs = await import('node:fs');
  const path = await import('node:path');
  const root = path.dirname(import.meta.dirname);
  const provider = fs.readFileSync(
    path.join(root, 'dist', 'firefox', 'shared', 'provider.js'), 'utf8',
  );
  const content = fs.readFileSync(
    path.join(root, 'dist', 'firefox', 'shared', 'content.js'), 'utf8',
  );
  for (const name of ['buildState', 'isMeaningfulChange', 'shouldSend', 'providerForURL']) {
    assert.ok(new RegExp(`function ${name}\\b`).test(provider), `${name} missing from provider.js`);
  }
  for (const name of ['buildState', 'shouldSend', 'providerForURL']) {
    assert.ok(content.includes(name), `${name} unused by content.js`);
  }
  assert.ok(/const HEARTBEAT_MS/.test(provider), 'the heartbeat interval survived the build');
});

test('an unchanged call still reports before the app stops trusting it', () => {
  const state = { provider: 'meet', state: 'in_call', meetingId: 'abc', url: 'u', title: 't', muted: false };
  // Nothing changed and the last message was recent: stay quiet.
  assert.equal(shouldSend(state, state, 1000, 1000 + HEARTBEAT_MS - 1), false);
  // Nothing changed but the app is about to treat the tab as silent.
  assert.equal(shouldSend(state, state, 1000, 1000 + HEARTBEAT_MS), true);
  // A change always sends, however recent the last message was.
  assert.equal(shouldSend(state, { ...state, state: 'ended' }, 1000, 1001), true);
  // The first snapshot of a tab always sends.
  assert.equal(shouldSend(null, state, 0, 500), true);
});

// --- roster -----------------------------------------------------------------

test('a tile without an identifier is dropped rather than guessed at', () => {
  // The identifier is what ties a person to a voice. A made-up one ties them
  // to the wrong voice, which is worse than leaving the cluster unnamed.
  const people = rosterFromTiles([
    { id: 'spaces/x/devices/406', name: 'Ada' },
    { id: '', name: 'Nameless' },
    { name: 'No id at all' },
  ]);
  assert.equal(people.length, 1);
  assert.equal(people[0].id, 'spaces/x/devices/406');
});

test('a duplicate tile collapses to one person', () => {
  // Meet renders a participant in the grid and again in the people panel.
  const people = rosterFromTiles([
    { id: 'd406', name: 'Ada' },
    { id: 'd406', name: 'Ada' },
    { id: 'd409', name: 'Grace' },
  ]);
  assert.equal(people.length, 2);
});

test('a name arriving later fills in a blank one', () => {
  const people = rosterFromTiles([{ id: 'd406' }, { id: 'd406', name: 'Ada' }]);
  assert.equal(people[0].name, 'Ada');
});

test('a meter that changed recently is speaking, one that settled is not', () => {
  // Meet animates a per-participant level meter while someone talks and lets it
  // settle when they stop. Reading the animation rather than a class name means
  // no selector has to be kept in step with whatever Meet renames next.
  //
  // Timed at the real read cadence of 500 ms, because that is what broke: a hold
  // shorter than the gap between reads expires before the next read can renew
  // it, so the floor drops on every tick and no turn ever grows.
  const tracker = createSpeakingTracker();
  assert.equal(tracker.update([{ id: 'd406', meter: 'a' }], 0), null);
  assert.equal(tracker.update([{ id: 'd406', meter: 'b' }], 500), 'd406');
  assert.equal(tracker.update([{ id: 'd406', meter: 'c' }], 1000), 'd406');
  // Settled: the meter stops changing and the hold runs out.
  assert.equal(tracker.update([{ id: 'd406', meter: 'c' }], 1500), 'd406');
  assert.equal(tracker.update([{ id: 'd406', meter: 'c' }], 3000), null);
});

test('a turn survives the gap between reads', () => {
  // Ten seconds of continuous speech has to come out as one turn, not twenty.
  // Six seconds in a single turn is what makes somebody a speaker downstream.
  const tracker = createSpeakingTracker();
  let held = 0;
  for (let t = 0; t <= 10_000; t += 500) {
    if (tracker.update([{ id: 'd406', meter: `m${t}` }], t) === 'd406') held += 1;
  }
  assert.ok(held >= 19, `floor held on ${held} of 21 reads`);
});

test('the floor goes to whoever changed most recently', () => {
  const tracker = createSpeakingTracker();
  tracker.update([{ id: 'a', meter: '1' }, { id: 'b', meter: '1' }], 0);
  tracker.update([{ id: 'a', meter: '2' }, { id: 'b', meter: '1' }], 500);
  assert.equal(tracker.update([{ id: 'a', meter: '2' }, { id: 'b', meter: '2' }], 1000), 'b');
});

test('a roster of one is still a roster', () => {
  // A call can legitimately hold one person, and reporting nothing would read
  // as the sensor being broken.
  assert.equal(rosterFromTiles([{ id: 'd406', name: 'Ada' }]).length, 1);
});

test('the roster rides along in the state message', () => {
  const state = buildState({
    href: 'https://meet.google.com/abc-defg-hij',
    title: 'Meet',
    controls: [leaveControl],
    pageText: '',
    tabId: 3,
    now: 1000,
    people: [{ id: 'd406', name: 'Ada', isSelf: true, muted: false }],
    activeSpeaker: 'd406',
  });
  assert.equal(state.people.length, 1);
  assert.equal(state.activeSpeaker, 'd406');
});

test('no roster leaves the fields off entirely', () => {
  // Absent means the page did not say. An empty array would claim an empty room.
  const state = buildState({
    href: 'https://meet.google.com/abc-defg-hij',
    title: 'Meet',
    controls: [leaveControl],
    pageText: '',
    tabId: 3,
    now: 1000,
  });
  assert.equal(state.people, undefined);
  assert.equal(state.activeSpeaker, undefined);
});

test('the floor moving is a change worth sending', () => {
  const base = {
    provider: 'meet', state: 'in_call', meetingId: 'abc', url: 'u', title: 't',
    muted: false, activeSpeaker: 'a', people: [{ id: 'a' }, { id: 'b' }],
  };
  assert.equal(isMeaningfulChange(base, { ...base, activeSpeaker: 'b' }), true);
  assert.equal(isMeaningfulChange(base, { ...base }), false);
});

test('someone joining is a change worth sending', () => {
  const base = { provider: 'meet', state: 'in_call', people: [{ id: 'a' }] };
  assert.equal(
    isMeaningfulChange(base, { ...base, people: [{ id: 'a' }, { id: 'b' }] }),
    true
  );
});

test('a zoom row label yields name, self and mute state', () => {
  // Measured on the web client: the label is the whole surface. The row id is
  // a list position and no element carries a participant identifier.
  assert.deepEqual(
    zoomParticipantFromLabel('Marlow Fenn (Host, me),computer audio muted,video off'),
    { name: 'Marlow Fenn', isSelf: true, muted: true }
  );
  assert.deepEqual(
    zoomParticipantFromLabel('A 2 (Guest),computer audio unmuted,video off'),
    { name: 'A 2', isSelf: false, muted: false }
  );
});

test('a zoom label without an audio clause still names the person', () => {
  assert.deepEqual(
    zoomParticipantFromLabel('Rowan Placeholder (Co-host)'),
    { name: 'Rowan Placeholder', isSelf: false, muted: undefined }
  );
});

test('a zoom row with no audio connected names the person without the status', () => {
  // Measured on Zoom's web client, 10 December 2026: a participant who joined
  // without audio has a row labelled this way, beside their own named row.
  assert.deepEqual(
    zoomParticipantFromLabel('Teo Park ,no audio connected,video off'),
    { name: 'Teo Park', isSelf: false, muted: undefined }
  );
});

test('a zoom name containing parentheses keeps them', () => {
  // Only a trailing role list is stripped, and only a role reading exactly
  // "me" marks the local user: a person named Me Someone does not.
  assert.deepEqual(
    zoomParticipantFromLabel('Ada (she/her) (Guest),computer audio muted,video off'),
    { name: 'Ada (she/her)', isSelf: false, muted: true }
  );
});

test('an empty or roleless-empty zoom label is nobody', () => {
  assert.equal(zoomParticipantFromLabel(''), null);
  assert.equal(zoomParticipantFromLabel('   '), null);
  assert.equal(zoomParticipantFromLabel('(Host, me),computer audio muted,video off'), null);
});

// --- Meet tile names -------------------------------------------------------

test('a control built around the name is not a name', () => {
  // Measured on a Meet call of 10 September 2026: the tile read
  // `Pin Bryn Callister to your main screen`, nothing in the chrome list
  // matched, and the whole string became a participant's name.
  assert.equal(meetTileName('Pin Bryn Callister to your main screen'), undefined);
  assert.equal(meetTileName('Unpin Bryn Callister from your main screen'), undefined);
  // The name below it still wins.
  assert.equal(
    meetTileName('Pin Bryn Callister to your main screen\nBryn Callister'),
    'Bryn Callister'
  );
  // And a person whose name starts with the verb keeps it.
  assert.equal(meetTileName('Pinar Aksoy'), 'Pinar Aksoy');
});

test("a tile button's label above the name is not a name", () => {
  // Measured on Meet calls between 25 November and 9 December 2026: each of
  // these arrived as a participant's whole name, and the app then put one of
  // them on a remote voice. The tile renders its buttons' text on lines above
  // the name.
  assert.equal(
    meetTileName("Mute this participant's microphone\nBryn Callister"),
    'Bryn Callister'
  );
  assert.equal(meetTileName('Reframe\nBryn Callister'), 'Bryn Callister');
  assert.equal(meetTileName('Backgrounds and effects\nBryn Callister'), 'Bryn Callister');
  assert.equal(meetTileName('Zoom in\nBryn Callister'), 'Bryn Callister');
  assert.equal(
    meetTileName('Others might still see your full video.\nBryn Callister'),
    'Bryn Callister'
  );
  assert.equal(meetTileName("Mute this participant's microphone"), undefined);
  assert.equal(meetTileName("You can't turn on the mic here\nBryn Callister"), 'Bryn Callister');
  assert.equal(meetParticipantName({ rowLabel: "You can't turn on the mic here" }), undefined);
  assert.equal(meetTileName("Mute this participant's microphonemore_vert"), undefined);
  assert.equal(meetTileName('You can’t turn on the mic here.'), undefined);
  assert.equal(meetTileName('Mute this participant’s microphone'), undefined);
  assert.equal(meetTileName("Bryn CallisterYou can't turn on the mic here"), 'Bryn Callister');
});

test("a people-panel row's label is the name", () => {
  // Measured on a live call on 9 December 2026: the row is a listitem whose
  // aria-label is the name alone, while its text carries the host badge and
  // control labels Meet adds over time.
  assert.equal(meetParticipantName({ rowLabel: 'Bryn Callister' }), 'Bryn Callister');
});

test("a grid tile's marked name is the name", () => {
  // The tile's notranslate name element. A label Meet adds above it is in the
  // tile's text but not in this element, so it cannot be read as the name.
  assert.equal(meetParticipantName({ nameTexts: ['Bryn Callister'] }), 'Bryn Callister');
});

test('a marked name that turns out to be an icon or a control is passed over', () => {
  // If Meet ever moves the mark onto an icon or a control, the same filter as
  // the text path applies, and the next candidate is tried.
  assert.equal(
    meetParticipantName({ rowLabel: 'more_vert', nameTexts: ['keep_outline', 'Bryn Callister'] }),
    'Bryn Callister'
  );
  assert.equal(meetParticipantName({ nameTexts: ['Reframe'] }), undefined);
});

test("without Meet's marks there is no marked name", () => {
  // The content script then falls back to meetTileName on the tile's text.
  assert.equal(meetParticipantName({ nameTexts: [] }), undefined);
  assert.equal(meetParticipantName({}), undefined);
  assert.equal(meetParticipantName(), undefined);
});

test('a ligature glued to the name is cut off it', () => {
  // Both measured on recordings on disk.
  assert.equal(
    meetTileName("Renée Balfourwarning_amberThis person isn't signed in with a Google Account"),
    'Renée Balfour'
  );
  assert.equal(meetTileName('keepBryn CallisterPresentation'), 'Bryn Callister');
  // A pin glued to the front of a pin control left the whole control standing.
  assert.equal(meetTileName('push_pinPin Bryn Callister to your main screen'), undefined);
  // A line that is nothing but the filled pin is not a name either.
  assert.equal(meetTileName('keep'), undefined);
  assert.equal(meetTileName('keep\nBryn Callister'), 'Bryn Callister');
  // And the word only cuts a name where it is glued on, because Meet rooms
  // are named with it.
  assert.equal(meetTileName('Q3 Presentation Host'), 'Q3 Presentation Host');
  assert.equal(meetTileName('Presentation Room 3'), 'Presentation Room 3');
  // A person whose name simply starts with one of those words keeps it.
  assert.equal(meetTileName('Keeper Onyekwere'), 'Keeper Onyekwere');
  assert.equal(meetTileName('keeper onyekwere'), 'keeper onyekwere');
  assert.equal(meetTileName('Devices Mbeki'), 'Devices Mbeki');
  assert.equal(meetTileName('Bryn CallisterPresentation'), 'Bryn Callister');
});

test('a grid tile name is the first line', () => {
  assert.equal(meetTileName('Bryn Callister\nsomething else'), 'Bryn Callister');
  assert.equal(meetTileName('  Ren\u00e9e Balfour  '), 'Ren\u00e9e Balfour');
});

test('a people-panel row is cut back to the name', () => {
  // Measured from a real recording. A panel row has no line break, so taking
  // the first line returned the whole run: the name, the host badge, an icon
  // ligature, and the mute tooltip, truncated mid-word at 80 characters.
  assert.equal(
    meetTileName("Bryn CallisterMeeting hostdevicesYou can't remotely mute Bryn Callister's microphone"),
    'Bryn Callister',
  );
  assert.equal(
    meetTileName('2303 TLVdomain_disabledVisitorAdmitmore_vertMore actions'),
    '2303 TLV',
  );
});

test('a ligature glued to the name does not eat the name', () => {
  // The cut has to land at the ligature, not at the start of the lowercase run
  // leading into it. Matching a pattern instead took "Bryn Callistermore_vert"
  // back to "Bryn C", and a wrong name is cached for the rest of the call.
  assert.equal(meetTileName('Bryn Callistermore_vertMore actions'), 'Bryn Callister');
  assert.equal(meetTileName('Marlow Fennmic_off'), 'Marlow Fenn');
  assert.equal(meetTileName('Ren\u00e9e Balfourmore_vert'), 'Ren\u00e9e Balfour');
  assert.equal(meetTileName('Bobmore_vert'), 'Bob');
});

test('a name is read through a leading blank line', () => {
  // Trimming after the split rather than before returned the empty first line,
  // so the tile got no name and was re-read with innerText on every tick.
  assert.equal(meetTileName('\nBryn Callister\nmore_vert'), 'Bryn Callister');
  assert.equal(meetTileName('  \n Ren\u00e9e Balfour'), 'Ren\u00e9e Balfour');
});

test('a cut does not leave dangling punctuation', () => {
  assert.equal(meetTileName('Bob (Presenting)'), 'Bob');
});

test('an icon ligature on its own line is not a name', () => {
  // Measured from a real Meet recording on 3 September 2026. Meet renders the
  // tile's own controls above the name, so the first line was the pin icon's
  // ligature and the name sat on the line below it. Four people came back as
  // `keep_outline` and a fifth as `frame_person`, and because a speaker chip is
  // keyed by the name, four different voices collapsed into one chip.
  assert.equal(meetTileName('keep_outline\nBryn Callister'), 'Bryn Callister');
  assert.equal(meetTileName('frame_person\nRen\u00e9e Balfour'), 'Ren\u00e9e Balfour');
  assert.equal(meetTileName('keep_outline\nmic_off\nBob'), 'Bob');
});

test('a ligature this build has never seen is still not a name', () => {
  // The list went stale once already: it knows `push_pin`, and Meet renamed the
  // pin to `keep_outline` underneath it. A whole line that is one snake_case
  // token is an icon either way, so a rename cannot put a new icon's name on a
  // person before anybody notices.
  assert.equal(meetTileName('some_future_icon\nBob'), 'Bob');
});

test('a tile that is nothing but its icon yields no name', () => {
  assert.equal(meetTileName('keep_outline'), undefined);
  assert.equal(meetTileName('keep_outline\nframe_person'), undefined);
});

test('a row that is chrome all the way down yields no name', () => {
  // Nothing is better than something wrong: an unnamed sensor key renders
  // through the fallback and waits for a person, and a wrong name does not.
  assert.equal(meetTileName('more_vertMore actions'), undefined);
  assert.equal(meetTileName('   '), undefined);
  assert.equal(meetTileName(null), undefined);
});

// --- Who holds the floor ---------------------------------------------------

const metered = (id, meter) => ({ id, meter, hasMeter: true });

test('tiles changing together name nobody', () => {
  // The 863-second turn. Meet renamed the meter element, every tile fell back
  // to its whole class string, and any DOM churn moved all of them at once.
  // The tie went to whichever tile was seen first, so one participant held the
  // floor for fourteen minutes and every remote word in the meeting was filed
  // under their name.
  const tracker = createSpeakingTracker();
  tracker.update([metered('a', '1'), metered('b', '1'), metered('c', '1')], 0);
  assert.equal(
    tracker.update([metered('a', '2'), metered('b', '2'), metered('c', '2')], 500),
    null,
  );
});

test('one tile changing alone still holds the floor', () => {
  const tracker = createSpeakingTracker();
  tracker.update([metered('a', '1'), metered('b', '1')], 0);
  assert.equal(tracker.update([metered('a', '2'), metered('b', '1')], 500), 'a');
});

test('a tile with no meter cannot hold the floor while another has one', () => {
  // A people-panel row carries no level meter, so its churn is layout rather
  // than audio. It stays in the roster and out of the floor.
  const tracker = createSpeakingTracker();
  tracker.update([metered('grid', '1'), { id: 'panel', meter: 'x', hasMeter: false }], 0);
  assert.equal(
    tracker.update([metered('grid', '1'), { id: 'panel', meter: 'y', hasMeter: false }], 500),
    null,
  );
  assert.equal(
    tracker.update([metered('grid', '2'), { id: 'panel', meter: 'z', hasMeter: false }], 1000),
    'grid',
  );
});

test('the grid tile and its panel row are one participant', () => {
  // Meet gives both the same data-participant-id. Left unmerged, each tick
  // wrote that id's meter twice with two different strings, so every
  // participant registered a change on every tick and the floor went to
  // whichever id was seen first. That is the 863-second turn, and it is why
  // the roster in that recording has five entries and not ten.
  const tick = (n) => [
    { id: '356', meter: `grid${n}`, hasMeter: true },
    { id: '356', meter: `panel${n}`, hasMeter: false },
    { id: '357', meter: 'grid', hasMeter: true },
    { id: '357', meter: `panel${n}`, hasMeter: false },
  ];
  const tracker = createSpeakingTracker();
  tracker.update(tick(0), 0);
  // 356's real meter moved and 357's did not, so 356 holds the floor. Before
  // the merge both ids changed every tick and the answer was always the first.
  assert.equal(tracker.update(tick(1), 500), '356');
  const still = [
    { id: '356', meter: 'grid1', hasMeter: true },
    { id: '356', meter: 'panel2', hasMeter: false },
    { id: '357', meter: 'grid', hasMeter: true },
    { id: '357', meter: 'panel2', hasMeter: false },
  ];
  // Only panel churn this tick: nobody's meter moved, so the previous holder
  // stands rather than the floor jumping.
  assert.equal(tracker.update(still, 1000), '356');
});

test('one ambiguous tick does not blank the whole hold window', () => {
  // A tie says this tick is uninformative, not that the speaker stopped.
  // Returning null outright suppressed the floor for the full 1.5 s hold, which
  // splits a turn that the previous change still explains.
  const tracker = createSpeakingTracker();
  tracker.update([metered('a', '1'), metered('b', '1')], 0);
  assert.equal(tracker.update([metered('a', '2'), metered('b', '1')], 500), 'a');
  assert.equal(tracker.update([metered('a', '3'), metered('b', '2')], 1000), 'a');
});

test('with no meter anywhere the old tie-break still decides', () => {
  // Meet rotates the meter element's name. When it does, no tile has one and
  // this falls back to what shipped before: something is named rather than
  // nothing. Returning null here instead would collapse every turn to a single
  // read and name nobody for the whole call, which is the failure this file
  // already records having shipped once.
  const tracker = createSpeakingTracker();
  const soup = (id, meter) => ({ id, meter, hasMeter: false });
  tracker.update([soup('a', '1'), soup('b', '1')], 0);
  assert.equal(tracker.update([soup('a', '2'), soup('b', '2')], 500), 'a');
});

test('the relay keeps the time the content script observed the state', () => {
  const envelope = relayEnvelope({ type: 'state', sentAt: 1000 }, 7, 0);
  assert.equal(envelope.sentAt, 1000);
  assert.equal(envelope.tabId, 7);
  assert.equal(envelope.otherAudibleTabs, 0);
  assert.equal(envelope.type, 'state');
});

test('a message with no time gets one at the relay', () => {
  const before = Date.now();
  const envelope = relayEnvelope({ type: 'state' }, 3, undefined);
  assert.ok(envelope.sentAt >= before);
  assert.ok(envelope.sentAt <= Date.now());
  assert.equal(envelope.tabId, 3);
});

test('a prejoin or waiting room carries the meeting in its address', () => {
  // The content script runs on every page of a provider's site, and Zoom's
  // Workplace home shows a join control on every visit.
  const now = 1787070000000;
  const home = buildState({
    href: 'https://app.zoom.us/wc?ref_from=waffle_zwa',
    title: 'Zoom',
    controls: [{ ariaLabel: 'Join meeting' }],
    pageText: '',
    tabId: 3,
    now,
  });
  assert.equal(home.state, 'browsing');
  const waitingText = buildState({
    href: 'https://app.zoom.us/wc',
    title: 'Zoom',
    controls: [],
    pageText: 'Please wait while the page loads.',
    tabId: 3,
    now,
  });
  assert.equal(waitingText.state, 'browsing');
  const prejoin = buildState({
    href: 'https://app.zoom.us/wc/81771591841/join',
    title: 'Zoom',
    controls: [{ ariaLabel: 'Join meeting' }],
    pageText: '',
    tabId: 4,
    now,
  });
  assert.equal(prejoin.state, 'prejoin');
  assert.equal(prejoin.meetingId, '81771591841');
});

test('the hello names the wire shape the add-on speaks', () => {
  const hello = helloMessage('0.2.0.90', 1000);
  assert.equal(hello.type, 'hello');
  assert.equal(hello.extensionVersion, '0.2.0.90');
  assert.equal(hello.protocol, SENSOR_PROTOCOL);
  assert.equal(hello.sentAt, 1000);
  assert.ok(Number.isInteger(SENSOR_PROTOCOL) && SENSOR_PROTOCOL >= 2);
});

// A stand-in for a document: only what the readers call.
function fakeDocument(buttons, text = '') {
  return {
    querySelectorAll: () => buttons.map((b) => ({
      getAttribute: (name) => ({ 'aria-label': b.ariaLabel ?? null, 'aria-pressed': null, 'data-tooltip': null })[name],
      textContent: b.text ?? '',
    })),
    body: { innerText: text },
  };
}

test('a leave control inside Zoom\'s frame counts as being in the call', () => {
  // Zoom draws its client inside a same-origin frame; the top document holds
  // only page chrome. Reading the top document alone never saw the call.
  const top = fakeDocument([{ ariaLabel: 'Open menu' }]);
  const frame = fakeDocument([{ ariaLabel: 'Leave', text: 'Leave' }]);
  const controls = controlsFromDocuments([top, frame]);
  assert.equal(stateFromControls(controls, pageTextFromDocuments([top, frame])), 'in_call');
});

test('Zoom\'s plain Leave button means in a call, but not in a waiting room', () => {
  const leave = { ariaLabel: 'Leave', text: 'Leave' };
  assert.equal(stateFromControls([leave]), 'in_call');
  // The waiting room shows the same button under its waiting text.
  assert.equal(
    stateFromControls([leave], 'Please wait, the meeting host will let you in soon.'),
    'waiting',
  );
  // A host in a call sees the waiting room listed in the participants panel.
  assert.equal(stateFromControls([leave], 'Waiting Room (2) Admit all'), 'in_call');
  // A label that merely starts with the word is not the control.
  assert.equal(stateFromControls([{ text: 'Leave a comment' }]), 'browsing');
});

test('page text comes from every document, top first', () => {
  const top = fakeDocument([], 'chrome');
  const frame = fakeDocument([], 'Please wait');
  assert.match(pageTextFromDocuments([top, frame]), /chrome[\s\S]*Please wait/);
});

test('a Slack huddle is a call while its Leave Huddle button shows', () => {
  // The huddle window and the main window's huddle bar both carry one.
  assert.equal(stateFromControls([{ ariaLabel: 'Leave Huddle' }, { ariaLabel: 'Mute microphone' }]), 'in_call');
  assert.equal(stateFromControls([{ ariaLabel: 'Leave huddle' }]), 'in_call');
  // Someone else's huddle in a conversation, and the window before a huddle
  // starts, are not a call.
  assert.equal(stateFromControls([{ ariaLabel: 'Join Huddle', text: 'Join Huddle' }]), 'browsing');
  assert.equal(stateFromControls([{ text: 'Start Huddle' }]), 'browsing');
});

test('Slack huddle tiles name the account, and mark your own', () => {
  assert.deepEqual(
    slackParticipantFromTile('huddle-grid-gridcell-self_U0SYNTH0001', "View Marlow Fenn's profile"),
    { id: 'U0SYNTH0001', name: 'Marlow Fenn', isSelf: true },
  );
  assert.deepEqual(
    slackParticipantFromTile(
      'huddle-grid-gridcell-d1655d88-02f1-133d-b642-4ce4d33a1720_U0SYNTH0002', "View Rowan Ashby's profile",
    ),
    { id: 'U0SYNTH0002', name: 'Rowan Ashby', isSelf: false },
  );
  // A tile whose label says something else still names the account.
  assert.deepEqual(
    slackParticipantFromTile('huddle-grid-gridcell-self_U0SYNTH0001', 'Audio'),
    { id: 'U0SYNTH0001', name: undefined, isSelf: true },
  );
});

test('Slack tiles that are not a person are skipped', () => {
  // Slack draws a tile before its session resolves and writes `pending` where
  // the account goes, and each tile has an offscreen description node.
  assert.equal(slackParticipantFromTile('huddle-grid-gridcell-U0SYNTH0002_pending', null), null);
  assert.equal(
    slackParticipantFromTile('huddle-grid-gridcell-self_U0SYNTH0001-a11y_huddle_peer_tile_description', null),
    null,
  );
  assert.equal(slackParticipantFromTile('message-list_U0SYNTH0001', null), null);
});

test('a site reader that finds the call itself overrides the control scan', () => {
  // The scan keeps the first 200 controls, and a busy Slack or Discord page
  // can push the leave control past them; a reader that finds its own leave
  // control says so directly.
  const base = {
    href: 'https://app.slack.com/client/T0SYNTH01/D0SYNTH01', title: 'x', controls: [], pageText: '',
    tabId: null, now: 1,
  };
  assert.equal(buildState({ ...base, inCall: true }).state, 'in_call');
  assert.equal(buildState({ ...base, inCall: false }).state, 'browsing');
  assert.equal(buildState({ ...base, controls: [{ ariaLabel: 'Leave huddle' }] }).state, 'in_call');
  // A reader that is sure there is no call is final: a bot's "Hang up" button
  // in a Discord message is not a call.
  assert.equal(buildState({ ...base, inCall: false, controls: [{ text: 'Hang up' }] }).state, 'browsing');
  // A reader that cannot tell leaves it to the controls.
  assert.equal(buildState({ ...base, inCall: undefined, controls: [{ text: 'Hang up' }] }).state, 'in_call');
});

test('a Disconnect control is no call on another site', () => {
  // Discord's reader finds its voice panel itself; a bare Disconnect button
  // anywhere else says nothing about a call.
  assert.equal(stateFromControls([{ ariaLabel: 'Disconnect' }]), 'browsing');
  // A voice channel you have not joined shows who is in it and a join button.
  assert.equal(stateFromControls([{ text: 'Join Voice' }]), 'browsing');
});

test('Discord\'s mute switch says whether you are muted by its checked state', () => {
  // The switch keeps the label "Mute" either way and flips aria-checked.
  assert.equal(mutedFromControls([{ ariaLabel: 'Mute', ariaChecked: 'true' }]), true);
  assert.equal(mutedFromControls([{ ariaLabel: 'Mute', ariaChecked: 'false' }]), false);
  assert.equal(mutedFromControls([{ ariaLabel: 'Mute' }]), false);
});

test('the controls carry a switch\'s checked state', () => {
  const doc = {
    querySelectorAll: () => [{
      getAttribute: (name) => ({ 'aria-label': 'Mute', 'aria-checked': 'true' })[name] ?? null,
      textContent: '',
    }],
    body: { innerText: '' },
  };
  assert.equal(mutedFromControls(controlsFromDocuments([doc])), true);
});

test('a Discord voice row names the person and says whether they are muted', () => {
  assert.deepEqual(discordPersonFromLabel('Marlow Fenn, Muted'), { name: 'Marlow Fenn', muted: true });
  assert.deepEqual(discordPersonFromLabel('Marlow Fenn, Deafened'), { name: 'Marlow Fenn', muted: true });
  assert.deepEqual(discordPersonFromLabel('Avery Example'), { name: 'Avery Example', muted: false });
  assert.equal(discordPersonFromLabel('  '), null);
  assert.equal(discordPersonFromLabel(null), null);
});

test('a Discord avatar names its user only when it is the user\'s own picture', () => {
  assert.equal(
    discordUserIDFromAvatar('url("https://cdn.discordapp.com/avatars/100000000000000001/abc123.webp?size=48")'),
    '100000000000000001',
  );
  // Default avatars are shared pictures that name nobody.
  assert.equal(discordUserIDFromAvatar('url("https://discord.com/assets/0123456789abcdef.png")'), null);
  assert.equal(discordUserIDFromAvatar(''), null);
});

test('a Discord channel link gives the channel', () => {
  assert.equal(discordChannelIDFromHref('/channels/200000000000000001/200000000000000002'), '200000000000000002');
  assert.equal(discordChannelIDFromHref('/channels/@me/200000000000000003'), '200000000000000003');
  assert.equal(discordChannelIDFromHref('/store'), null);
});

test('Discord is in a call whenever its voice panel offers Disconnect, link or not', () => {
  // A direct-message call or a Stage channel may show the panel without a
  // link to a server channel; the link names the call, the button is the call.
  const doc = (found) => ({ querySelector: (selector) => (selector.includes('Disconnect') && found ? {} : null) });
  assert.equal(discordInCall(doc(true)), true);
  assert.equal(discordInCall(doc(false)), false);
  // Only the voice panel's own section: a Disconnect button elsewhere, such as
  // one unlinking an account in Settings > Connections, is not a call.
  const panelOnly = { querySelector: (s) => (/User status and settings/.test(s) && /Disconnect/.test(s) ? {} : null) };
  const elsewhere = { querySelector: (s) => (/User status and settings/.test(s) ? null : (/Disconnect/.test(s) ? {} : null)) };
  assert.equal(discordInCall(panelOnly), true);
  assert.equal(discordInCall(elsewhere), false);
});

test('Discord is in a call in any language, from its voice panel\'s structure', () => {
  // With Discord set to another language neither the button's label nor the
  // section's is English. The panel's section and its connection status keep
  // the class names Discord builds them with.
  const localized = { querySelector: (s) => (/panels_/.test(s) && /rtcConnectionStatus/.test(s) ? {} : null) };
  assert.equal(discordInCall(localized), true);
  assert.equal(discordInCall({ querySelector: () => null }), false);
});

test('a call reported by a page that just changed waits until it holds', () => {
  const settler = createCallSettler({ settleMs: 1_000 });
  const waiting = { state: 'waiting' };
  const inCall = { state: 'in_call' };
  // Meet shows Leave call a moment before its waiting line: a third of a
  // second of in_call must not reach Pipit.
  assert.equal(settler.settle(waiting, inCall, 10_000), null);
  assert.equal(settler.settle(waiting, inCall, 10_300), null);
  assert.equal(settler.settle(waiting, waiting, 10_400), waiting);
  // A real admission goes through once it has held for the settle time.
  assert.equal(settler.settle(waiting, inCall, 20_000), null);
  assert.equal(settler.settle(waiting, inCall, 20_500), null);
  assert.equal(settler.settle(waiting, inCall, 21_000), inCall);
  // Once in the call, and for every other state, nothing is held back.
  assert.equal(settler.settle(inCall, inCall, 21_500), inCall);
  assert.equal(settler.settle(inCall, waiting, 22_000), waiting);
  assert.equal(settler.settle(null, { state: 'browsing' }, 23_000).state, 'browsing');
});

// FaceTime on the web: its Leave button is a `ui-button` with a role and an
// id, and the waiting line is an alert toast.
function faceTimePage({ leave, toasts = [] }) {
  return {
    querySelector: (selector) => (selector.includes('callcontrols-leave-button') && leave ? {} : null),
    querySelectorAll: (selector) => (selector === '[role="alert"]' ? toasts.map((text) => ({ textContent: text })) : []),
  };
}

test('FaceTime on the web is in a call once let in, from its Leave button', () => {
  assert.equal(faceTimeInCall(faceTimePage({ leave: true })), true);
  // Other toasts in a call do not hold it back.
  assert.equal(faceTimeInCall(faceTimePage({ leave: true, toasts: ['A Guest joined'] })), true);
  // The guest waiting to be let in already has the Leave button.
  assert.equal(faceTimeInCall(faceTimePage({ leave: true, toasts: ['Waiting to be let in…'] })), false);
  // The name screen and the join screen have no Leave button.
  assert.equal(faceTimeInCall(faceTimePage({ leave: false })), false);
});

test('Zoom\'s waiting room is waiting in its newer wording too', () => {
  assert.equal(
    stateFromControls([{ ariaLabel: 'Exit', text: 'Exit' }], 'Host has joined. We’ve let them know you’re here.'),
    'waiting',
  );
  assert.equal(stateFromControls([], 'Host has joined. We\'ve let them know you\'re here.'), 'waiting');
});

test('Meet\'s screen after leaving a call reports the call as ended', () => {
  // The page keeps the meeting's title, so without this the window-title
  // fallback took the page for a live call when another tab opened the
  // microphone.
  const left = [{ ariaLabel: null, text: 'Rejoin' }, { ariaLabel: null, text: 'Return to home screen' }];
  assert.equal(stateFromControls(left, 'You left the meeting'), 'ended');
  // A call with a Rejoin control somewhere is still the call.
  assert.equal(stateFromControls([...left, leaveControl], ''), 'in_call');
});

test('only the page\'s own left screen marks the call as left', () => {
  const left = [{ ariaLabel: 'Rejoin', text: 'Rejoin' }, { text: 'Return to home screen' }];
  assert.equal(stateFromControls(left, ''), 'ended');
  assert.equal(stateFromControls([{ ariaLabel: 'Rejoin', tooltip: 'Rejoin', text: 'Rejoin' }], ''), 'ended');
  const state = buildState({
    href: 'https://meet.google.com/abc-defg-hij', title: 'Meet - abc-defg-hij', controls: left,
    pageText: '', tabId: null, now: 1,
  });
  assert.equal(state.leftCall, true);
  const inCall = buildState({
    href: 'https://meet.google.com/abc-defg-hij', title: 'Meet - abc-defg-hij', controls: [leaveControl],
    pageText: '', tabId: null, now: 1,
  });
  assert.equal(inCall.leftCall, false);
});

test('Discord rows read their mute state in English and leave other languages unknown', () => {
  assert.deepEqual(discordPersonFromLabel('Avery Example'), { name: 'Avery Example', muted: false });
  assert.deepEqual(discordPersonFromLabel('Avery Example, Muted'), { name: 'Avery Example', muted: true });
  assert.deepEqual(discordPersonFromLabel('Avery Example, Video'), { name: 'Avery Example', muted: false });
  // A state in another language is not read as unmuted.
  assert.deepEqual(discordPersonFromLabel('Avery Example, Stummgeschaltet'), { name: 'Avery Example', muted: undefined });
});

test('Discord\'s own tile is found by the username after its label\'s last comma, in any language', () => {
  assert.equal(discordUsernameFromTileLabel('Call tile, avery4335'), 'avery4335');
  assert.equal(discordUsernameFromTileLabel('Kachel des Anrufs, avery4335'), 'avery4335');
  assert.equal(discordUsernameFromTileLabel('avery4335'), null);
  assert.equal(discordUsernameFromTileLabel(null), null);
});

test('Discord\'s mute switch is the account panel\'s first switch, whatever its label', () => {
  assert.equal(discordMuteSwitchState([{ ariaChecked: 'true' }, { ariaChecked: 'false' }]), true);
  assert.equal(discordMuteSwitchState([{ ariaChecked: 'false' }, { ariaChecked: 'true' }]), false);
  // A switch added above Mute and Deafen does not take Mute's place.
  assert.equal(discordMuteSwitchState([{ ariaChecked: 'false' }, { ariaChecked: 'true' }, { ariaChecked: 'false' }]), true);
  assert.equal(discordMuteSwitchState([]), null);
  assert.equal(discordMuteSwitchState([{ ariaChecked: 'true' }]), null);
});

test('a site reader\'s own mute reading wins over the controls', () => {
  const state = buildState({
    href: 'https://discord.com/channels/1/2', title: 'Discord', controls: [{ ariaLabel: 'Mute', ariaChecked: 'false' }],
    pageText: '', tabId: null, now: 1, inCall: true, muted: true,
  });
  assert.equal(state.muted, true);
});

// Teams marks its join screen and lobby with its own test ids, in any
// language and at any address: the whole app runs at /v2/, and a guest's join
// runs at /light-meetings/launch, neither with a meeting number.
function teamsPage(tids, hidden = []) {
  return {
    querySelector: (selector) => {
      const tid = tids.find((id) => selector.includes(`"${id}"`));
      if (!tid) return null;
      return { getClientRects: () => (hidden.includes(tid) ? [] : [{}]) };
    },
  };
}

test('Teams\' join screen and lobby are read from their own markers, at any address', () => {
  assert.equal(teamsStage(teamsPage(['calling-prejoin-screen'])), 'prejoin');
  assert.equal(teamsStage(teamsPage(['calling-lobby-screen'])), 'waiting');
  assert.equal(teamsStage(teamsPage([])), null);
  // A marker left in the page, hidden, after admission says nothing.
  assert.equal(teamsStage(teamsPage(['calling-lobby-screen'], ['calling-lobby-screen'])), null);
  for (const href of [
    'https://teams.microsoft.com/v2/',
    'https://teams.live.com/v2/',
    'https://teams.live.com/light-meetings/launch?p=abc&anon=true',
    'https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0',
  ]) {
    const prejoin = buildState({ href, title: 'Microsoft Teams', controls: [], pageText: '', tabId: 1, now: 1, stage: 'prejoin' });
    assert.equal(prejoin.state, 'prejoin', href);
    // The lobby shows a leave control; the marker still says it is the lobby.
    const lobby = buildState({
      href, title: 'Microsoft Teams', controls: [{ ariaLabel: 'Leave' }], pageText: '', tabId: 1, now: 1, stage: 'waiting',
    });
    assert.equal(lobby.state, 'waiting', href);
  }
});

test('a Teams chat page with mute buttons and waiting words is not a meeting', () => {
  const chat = buildState({
    href: 'https://teams.microsoft.com/v2/',
    title: 'Chat | Microsoft Teams',
    controls: [{ ariaLabel: 'Join now', text: 'Join now' }, { ariaLabel: 'Mute notifications' }, { ariaLabel: 'Mute conversation' }],
    pageText: 'please wait, I am on my commute',
    tabId: 1,
    now: 1,
    stage: teamsStage(teamsPage([])),
  });
  assert.equal(chat.state, 'browsing');
});
