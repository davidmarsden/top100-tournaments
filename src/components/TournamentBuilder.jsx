import { useEffect, useMemo, useState } from 'react';
import { isKnockoutOnly, isLeaguePhase } from '../context/TournamentProvider.jsx';
import { supabase } from '../lib/supabaseClient';

const groupSteps = [
  ['registration', 'Registration'],
  ['entrants', 'Entrants'],
  ['groups', 'Groups'],
  ['fixtures', 'Fixtures'],
  ['results', 'Results'],
  ['knockout', 'Knockout'],
  ['publish', 'Publish'],
  ['complete', 'Complete'],
];

const knockoutSteps = [
  ['registration', 'Registration'],
  ['entrants', 'Entrants'],
  ['knockout', 'Knockout draw'],
  ['results', 'Knockout results'],
  ['publish', 'Publish'],
  ['complete', 'Complete'],
];

// League-phase tournaments (World Club Cup, Youth Cup): pots and the league draw
// replace groups and group fixtures; everything is done in League Stage.
const leagueSteps = [
  ['registration', 'Registration'],
  ['entrants', 'Entrants'],
  ['league', 'League stage draw'],
  ['results', 'League results'],
  ['knockout', 'Knockout'],
  ['publish', 'Publish'],
  ['complete', 'Complete'],
];

const OPEN_RESULT_STATUSES = ['pending_confirmation', 'disputed', 'pending_admin_check', 'opponent_confirmed', 'appealed'];

// A voided fixture (for example the tie after a double forfeit) is resolved and
// must not hold the builder on "Enter results".
function isPlayed(match) {
  return match.status === 'played' || match.status === 'forfeit' || match.status === 'voided';
}

function roundRobinRounds(entries) {
  const teams = [...entries];
  if (teams.length % 2 === 1) teams.push({ bye: true });
  const rounds = [];
  let rotation = [...teams];

  for (let roundIndex = 0; roundIndex < teams.length - 1; roundIndex += 1) {
    const pairings = [];
    for (let index = 0; index < teams.length / 2; index += 1) {
      const first = rotation[index];
      const second = rotation[rotation.length - 1 - index];
      if (!first.bye && !second.bye) pairings.push(roundIndex % 2 === 0 ? [first, second] : [second, first]);
    }
    rounds.push(pairings);
    rotation = [rotation[0], rotation[rotation.length - 1], ...rotation.slice(1, -1)];
  }

  return rounds;
}

function buildGroupFixtureRows(tournamentId, groups, entries) {
  const entriesByGroup = entries.reduce((map, entry) => {
    if (!map.has(entry.group_code)) map.set(entry.group_code, []);
    map.get(entry.group_code).push(entry);
    return map;
  }, new Map());

  const rows = [];
  let matchOrder = 1;

  groups.forEach((group) => {
    const groupEntries = (entriesByGroup.get(group.code) || []).sort((a, b) => Number(a.pot || 99) - Number(b.pot || 99) || Number(a.seed || 999) - Number(b.seed || 999));
    const firstLegRounds = roundRobinRounds(groupEntries);
    const allRounds = [...firstLegRounds, ...firstLegRounds.map((round) => round.map(([home, away]) => [away, home]))];

    allRounds.forEach((roundPairings, roundIndex) => {
      roundPairings.forEach(([home, away]) => {
        rows.push({
          tournament_id: tournamentId,
          group_id: group.id,
          stage: 'group',
          round: 'MD' + (roundIndex + 1),
          leg: roundIndex < firstLegRounds.length ? 1 : 2,
          match_order: matchOrder++,
          home_entry_id: home.id,
          away_entry_id: away.id,
          home_placeholder: home.team_name,
          away_placeholder: away.team_name,
          bracket: 'Group Stage',
          status: 'scheduled',
        });
      });
    });
  });

  return rows;
}

export default function TournamentBuilder({ selectedTournament, preview, buildPreview, onNavigate, onRefresh }) {
  const [summary, setSummary] = useState(null);
  const [status, setStatus] = useState('Loading builder status...');
  const [loading, setLoading] = useState(false);
  const tournamentId = selectedTournament?.id;
  const knockoutOnly = isKnockoutOnly(selectedTournament);
  const leaguePhase = isLeaguePhase(selectedTournament);
  const steps = knockoutOnly ? knockoutSteps : leaguePhase ? leagueSteps : groupSteps;

  useEffect(() => {
    if (tournamentId) loadSummary();
  }, [tournamentId, selectedTournament?.tournament_structure, selectedTournament?.max_entries, selectedTournament?.knockout_teams]);

  const currentStep = useMemo(() => {
    if (!summary) return 'registration';
    if (summary.entries === 0) return 'registration';
    if (!summary.maxEntries || summary.entries < summary.maxEntries) return 'entrants';
    if (knockoutOnly) {
      if (summary.knockoutMatches === 0) return 'knockout';
      if (summary.knockoutPlayed < summary.knockoutMatches) return 'results';
      if (!summary.finalComplete) return summary.finalUnderReview ? 'results' : 'knockout';
      if (!selectedTournament?.is_public) return 'publish';
      if (!['completed', 'archived'].includes(String(selectedTournament?.status || '').toLowerCase())) return 'complete';
      return 'complete';
    }
    if (leaguePhase) {
      if (summary.leagueMatches === 0) return 'league';
      if (summary.leaguePlayed < summary.leagueMatches) return 'results';
      if (summary.knockoutMatches === 0 || !summary.finalComplete) return summary.knockoutPlayed < summary.knockoutMatches ? 'results' : 'knockout';
      if (!selectedTournament?.is_public) return 'publish';
      return 'complete';
    }
    if (summary.groups === 0) return 'groups';
    if (summary.groupMatches === 0) return 'fixtures';
    if (summary.groupPlayed < summary.groupMatches) return 'results';
    if (summary.knockoutMatches === 0) return 'knockout';
    if (summary.knockoutPlayed < summary.knockoutMatches) return 'results';
    if (!selectedTournament?.is_public) return 'publish';
    if (!['completed', 'archived'].includes(String(selectedTournament?.status || '').toLowerCase())) return 'complete';
    return 'complete';
  }, [summary, selectedTournament, knockoutOnly, leaguePhase]);

  async function loadSummary() {
    if (!tournamentId) return;
    setLoading(true);
    const [entriesResult, groupsResult, matchesResult, registrationsResult, submissionsResult] = await Promise.all([
      supabase.from('tournament_entries').select('id', { count: 'exact', head: true }).eq('tournament_id', tournamentId),
      supabase.from('groups').select('id', { count: 'exact', head: true }).eq('tournament_id', tournamentId),
      supabase.from('matches').select('id, stage, bracket, round, status, winner_entry_id').eq('tournament_id', tournamentId),
      supabase.from('tournament_registrations').select('id, status, promoted_entry_id').eq('tournament_id', tournamentId),
      supabase.from('manager_result_submissions').select('match_id, status'),
    ]);
    const error = entriesResult.error || groupsResult.error || matchesResult.error || registrationsResult.error || submissionsResult.error;
    if (error) {
      setStatus('Could not load builder status: ' + error.message);
      setLoading(false);
      return;
    }
    const matches = matchesResult.data || [];
    const groupMatches = matches.filter((match) => match.stage === 'group');
    const leagueMatches = matches.filter((match) => match.stage === 'league');
    const knockoutMatches = matches.filter((match) => match.stage === 'knockout');
    const finalMatches = knockoutMatches.filter((match) => match.round === 'Final');
    const finalMatchIds = new Set(finalMatches.map((match) => match.id));
    const finalUnderReview = (submissionsResult.data || []).some((submission) => finalMatchIds.has(submission.match_id) && OPEN_RESULT_STATUSES.includes(submission.status));
    const registrations = registrationsResult.data || [];
    setSummary({
      entries: entriesResult.count || 0,
      maxEntries: Number(selectedTournament.max_entries || 0),
      knockoutTeams: Number(selectedTournament.knockout_teams || 0),
      groups: groupsResult.count || 0,
      groupMatches: groupMatches.length,
      groupPlayed: groupMatches.filter(isPlayed).length,
      leagueMatches: leagueMatches.length,
      leaguePlayed: leagueMatches.filter(isPlayed).length,
      // The Cup last 16 (league 1-8 v play-off winners) is built in League Stage, not Knockout.
      cupPlayoffBuilt: knockoutMatches.some((match) => match.bracket === 'Cup' && match.round === 'Play-off'),
      cupR16Built: knockoutMatches.some((match) => match.bracket === 'Cup' && match.round === 'R16'),
      knockoutMatches: knockoutMatches.length,
      knockoutPlayed: knockoutMatches.filter(isPlayed).length,
      finalUnderReview,
      finalComplete: finalMatches.length > 0 && finalMatches.every((match) => isPlayed(match)) && finalMatches.some((match) => Boolean(match.winner_entry_id)) && !finalUnderReview,
      pendingRegistrations: registrations.filter((row) => row.status === 'pending').length,
      approvedUnpromoted: registrations.filter((row) => row.status === 'approved' && !row.promoted_entry_id).length,
    });
    setStatus('Builder status updated.');
    setLoading(false);
  }

  async function generateGroupPreview() {
    if (knockoutOnly) return onNavigate('Knockout');
    setLoading(true);
    setStatus('Loading entrants and generating seeded groups...');
    const { data, error } = await supabase.from('tournament_entries')
      .select('id, seed, rating, teams(name), managers(name, display_name)')
      .eq('tournament_id', tournamentId)
      .order('rating', { ascending: false });
    if (error) {
      setStatus('Could not load entrants: ' + error.message);
      setLoading(false);
      return;
    }
    const entrants = (data || []).map((entry) => ({
      id: entry.id,
      team_name: entry.teams?.name || 'Unknown team',
      manager_name: entry.managers?.display_name || entry.managers?.name || 'TBC',
      seed: entry.seed,
      rating: entry.rating,
    }));
    buildPreview(entrants);
    setStatus(`Generated a preview for ${entrants.length} entrants.`);
    setLoading(false);
    onNavigate('Groups');
  }

  async function generateFixtures() {
    if (knockoutOnly) return onNavigate('Knockout');
    if (!window.confirm(`Generate all group-stage fixtures for ${selectedTournament.name}?`)) return;
    setLoading(true);
    setStatus('Generating group-stage fixtures...');

    try {
      const [groupsResult, entriesResult, matchesResult] = await Promise.all([
        supabase.from('groups').select('id, code, group_order').eq('tournament_id', tournamentId).order('group_order', { ascending: true }),
        supabase.from('tournament_entries').select('id, seed, pot, group_code, teams(name)').eq('tournament_id', tournamentId),
        supabase.from('matches').select('id', { count: 'exact', head: true }).eq('tournament_id', tournamentId).eq('stage', 'group'),
      ]);
      const error = groupsResult.error || entriesResult.error || matchesResult.error;
      if (error) throw error;
      if (matchesResult.count) throw new Error('Group fixtures already exist.');

      const groups = groupsResult.data || [];
      const entries = (entriesResult.data || []).map((entry) => ({
        id: entry.id,
        seed: entry.seed,
        pot: entry.pot,
        group_code: entry.group_code,
        team_name: entry.teams?.name || 'Unknown team',
      }));

      if (!groups.length) throw new Error('Approve the groups before generating fixtures.');
      const unassigned = entries.filter((entry) => !entry.group_code);
      if (unassigned.length) throw new Error(`${unassigned.length} entrants do not have a group assignment.`);

      const fixtureRows = buildGroupFixtureRows(tournamentId, groups, entries);
      if (!fixtureRows.length) throw new Error('No fixtures could be generated from the saved groups.');

      const { error: insertError } = await supabase.from('matches').insert(fixtureRows);
      if (insertError) throw insertError;

      setStatus(`${fixtureRows.length} group-stage fixtures generated successfully.`);
      await onRefresh?.();
      await loadSummary();
      onNavigate('Fixtures');
    } catch (error) {
      setStatus('Fixture generation failed: ' + error.message);
    } finally {
      setLoading(false);
    }
  }

  async function markCompleted() {
    if (!window.confirm(`Archive ${selectedTournament.name}? This records the winners and runners-up, saves a full snapshot and switches the public page to its archive view.`)) return;
    setLoading(true);
    const { data, error } = await supabase.rpc('archive_tournament', { p_tournament_id: tournamentId, p_force: false });
    if (error) setStatus('Could not archive tournament: ' + error.message + ' Open Season Close for the full checklist.');
    else {
      setStatus(`Tournament archived with ${(data?.honours || []).length} honours. Run the prize draw from Season Close.`);
      await onRefresh?.();
      await loadSummary();
    }
    setLoading(false);
  }

  function actionFor(step) {
    if (step === 'registration') return { label: 'Manage registrations', action: () => onNavigate('Registration') };
    if (step === 'entrants') return { label: 'Review entrants', action: () => onNavigate('Entrants') };
    if (step === 'league') return { label: 'Set pots and make the league draw', action: () => onNavigate('League Stage') };
    if (leaguePhase && step === 'results') return summary?.leaguePlayed < summary?.leagueMatches
      ? { label: 'Follow league results', action: () => onNavigate('League Stage') }
      // Results is scoped to league fixtures for these tournaments; knockout scores are entered in Knockout.
      : { label: 'Enter knockout results', action: () => onNavigate('Knockout') };
    if (leaguePhase && step === 'knockout') {
      if (!summary?.knockoutMatches) return { label: 'Build the play-off and Shield last 32 in League Stage', action: () => onNavigate('League Stage') };
      if (summary.cupPlayoffBuilt && !summary.cupR16Built) return { label: 'Build the Cup last 16 in League Stage', action: () => onNavigate('League Stage') };
      return { label: 'Generate the next knockout round', action: () => onNavigate('Knockout') };
    }
    if (step === 'groups') return preview?.groups?.length
      ? { label: 'Review generated groups', action: () => onNavigate('Groups') }
      : { label: 'Generate groups', action: generateGroupPreview };
    if (step === 'fixtures') return { label: 'Generate fixtures', action: generateFixtures };
    if (step === 'results') return { label: knockoutOnly && summary?.finalUnderReview ? 'Review Final result' : knockoutOnly ? 'Enter knockout results' : 'Enter results', action: () => onNavigate('Results') };
    if (step === 'knockout') return { label: knockoutOnly ? (summary?.knockoutMatches ? 'Generate next knockout round' : 'Open seeded knockout draw') : 'Generate knockout', action: () => onNavigate('Knockout') };
    if (step === 'publish') return { label: 'Open public page settings', action: () => onNavigate('Public Page') };
    if (['completed', 'archived'].includes(String(selectedTournament?.status || '').toLowerCase())) return { label: 'Open Season Close', action: () => onNavigate('Season Close') };
    return { label: 'Complete and archive', action: markCompleted };
  }

  function stepState(key) {
    if (!summary) return 'waiting';
    const order = steps.map(([step]) => step);
    const currentIndex = order.indexOf(currentStep);
    const index = order.indexOf(key);
    if (index < currentIndex) return 'done';
    if (index === currentIndex) return 'current';
    return 'waiting';
  }

  if (!selectedTournament) return <p className="muted">Select a tournament first.</p>;
  const nextAction = actionFor(currentStep);

  return <div className="tournament-builder">
    <section className="entrant-panel builder-hero">
      <p className="eyebrow">Guided tournament builder</p>
      <h3>{selectedTournament.name}</h3>
      <p className="muted">{knockoutOnly ? 'This tournament skips groups and tables. Once the entrant list is final, the builder moves straight to the seeded knockout draw and keeps returning there between completed rounds until the Final is finished and its result is clear of review.' : 'The builder reads the saved tournament data and takes you to the next unfinished stage.'}</p>
      {summary && <div className="overview-metrics compact-metrics">
        <article><span>Entrants</span><strong>{summary.entries}/{summary.maxEntries || 'TBC'}</strong></article>
        {leaguePhase ? <>
          <article><span>Format</span><strong>League phase</strong></article>
          <article><span>League results</span><strong>{summary.leaguePlayed}/{summary.leagueMatches}</strong></article>
          <article><span>Knockout results</span><strong>{summary.knockoutPlayed}/{summary.knockoutMatches}</strong></article>
        </> : knockoutOnly ? <>
          <article><span>Format</span><strong>Knockout only</strong></article>
          <article><span>Knockout field</span><strong>{summary.knockoutTeams || 'TBC'}</strong></article>
          <article><span>Knockout results</span><strong>{summary.knockoutPlayed}/{summary.knockoutMatches}</strong></article>
        </> : <>
          <article><span>Groups</span><strong>{summary.groups}</strong></article>
          <article><span>Group results</span><strong>{summary.groupPlayed}/{summary.groupMatches}</strong></article>
          <article><span>Knockout results</span><strong>{summary.knockoutPlayed}/{summary.knockoutMatches}</strong></article>
        </>}
      </div>}
      <div className="button-row">
        <button type="button" onClick={nextAction.action} disabled={loading}>{loading ? 'Working...' : `Next: ${nextAction.label}`}</button>
        <button type="button" className="secondary" onClick={loadSummary} disabled={loading}>Refresh builder</button>
      </div>
      <p className="status">{status}</p>
    </section>

    <section className="builder-steps">
      {steps.map(([key, label], index) => {
        const state = stepState(key);
        const action = actionFor(key);
        return <article className={`builder-step ${state}`} key={key}>
          <span>{state === 'done' ? '✓' : index + 1}</span>
          <div><strong>{label}</strong><small>{state === 'done' ? 'Complete' : state === 'current' ? 'Next step' : 'Waiting'}</small></div>
          {state === 'current' && <button type="button" className="secondary" onClick={action.action} disabled={loading}>{action.label}</button>}
        </article>;
      })}
    </section>
  </div>;
}
