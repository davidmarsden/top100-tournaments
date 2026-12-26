import { useEffect, useState } from 'react';
import { supabase } from '../lib/supabaseClient';

const MIN = 20;
const MAX = 500;

// Short reports by the signed-in manager on their played matches (World Club Cup and Youth Cup).
// SM Sync supplies the score; the report appears with the result on the public tournament page.
export default function ManagerMatchReports({ selectedEntry, results = [] }) {
  const [reports, setReports] = useState({});
  const [drafts, setDrafts] = useState({});
  const [openId, setOpenId] = useState(null);
  const [showAll, setShowAll] = useState(false);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState('');

  const enabled = selectedEntry?.tournaments?.tournament_structure === 'league_knockout';
  // Latest first; a forfeit has no match to describe.
  const played = enabled
    ? results.filter((match) => match.status === 'played').sort((a, b) => String(b.fixture_date || '').localeCompare(String(a.fixture_date || '')))
    : [];
  const key = played.map((match) => match.id).join(',');

  useEffect(() => {
    setMessage('');
    setOpenId(null);
    setShowAll(false);
    if (!key) { setReports({}); return undefined; }
    let active = true;
    supabase.from('match_comments').select('match_id, comment')
      .eq('comment_type', 'manager_report').eq('manager_id', selectedEntry.manager_id).eq('status', 'visible')
      .in('match_id', key.split(',').map(Number))
      .then(({ data, error }) => {
        if (!active) return;
        if (error) setMessage('Could not load your match reports: ' + error.message);
        else setReports(Object.fromEntries((data || []).map((row) => [row.match_id, row.comment])));
      });
    return () => { active = false; };
  }, [key, selectedEntry?.id]);

  if (!played.length) return null;

  async function publish(match) {
    const text = (drafts[match.id] ?? reports[match.id] ?? '').trim();
    if (text.length < MIN) { setMessage(`Write at least ${MIN} characters.`); return; }
    setBusy(true);
    setMessage('');
    const { error } = await supabase.rpc('submit_match_report', { p_match_id: match.id, p_report: text });
    setBusy(false);
    if (error) { setMessage(error.message); return; }
    setReports((current) => ({ ...current, [match.id]: text }));
    setOpenId(null);
    setMessage('Report published. It now appears with the result on the tournament page.');
  }

  const shown = showAll ? played : played.slice(0, 3);
  return <section className="card portal-panel match-reports">
    <div className="card-header"><p className="eyebrow">Match reports</p><h2>How did it go?</h2><p className="muted">The score is added for you, so tell everyone about the match: the key moment, your tactics or a word for your opponent. Reports are optional and appear with the result on the public tournament page.</p></div>
    {message && <p className="status" role="status">{message}</p>}
    <div className="portal-fixtures">{shown.map((match) => {
      const home = match.home_entry?.teams?.name || 'TBC';
      const away = match.away_entry?.teams?.name || 'TBC';
      const report = reports[match.id];
      const draft = drafts[match.id] ?? report ?? '';
      const open = openId === match.id;
      return <article className="match-report-card" key={match.id}>
        <div className="match-report-card__top">
          <div><strong>{home} {match.home_score}–{match.away_score} {away}</strong><span>{match.round}</span></div>
          {!open && <button type="button" className={report ? 'secondary' : ''} onClick={() => { setOpenId(match.id); setMessage(''); }} disabled={busy}>{report ? 'Edit report' : 'Add a short match report'}</button>}
        </div>
        {!open && report && <p className="match-report-card__text">{report}</p>}
        {open && <div className="match-report-form">
          <label>Your report<textarea rows={4} maxLength={MAX} value={draft} onChange={(event) => setDrafts((current) => ({ ...current, [match.id]: event.target.value }))} placeholder="e.g. We went behind early, but switching to 4-3-3 at half-time turned it round." /></label>
          <div className="button-row"><button type="button" onClick={() => publish(match)} disabled={busy}>{busy ? 'Publishing…' : report ? 'Save changes' : 'Publish report'}</button><button type="button" className="secondary" onClick={() => setOpenId(null)} disabled={busy}>Cancel</button><small className="muted">{draft.length}/{MAX}</small></div>
        </div>}
      </article>;
    })}</div>
    {played.length > 3 && <button type="button" className="secondary" onClick={() => setShowAll((value) => !value)}>{showAll ? 'Show fewer' : `Show all ${played.length} matches`}</button>}
  </section>;
}
