import test from 'node:test';
import assert from 'node:assert/strict';
import { bodyFor } from '../netlify/functions/youth-cup-reminders.mjs';

const details = {
  club: 'Aston Villa', opponent: 'Bayern München', venue: 'Home', fixtureDate: '2027-01-02',
  round: 'Matchday 4', tournamentUrl: 'https://tournaments.smtop100.blog/top-100/youth-cup',
};

for (const type of ['fixture_assigned', 'day_before', 'deadline_day']) {
  test(`league-stage ${type} emails do not ask for the result`, () => {
    const { html, text } = bodyFor(type, { ...details, stage: 'league' });
    for (const body of [html, text]) {
      assert.match(body, /no need to submit the result/);
      assert.match(body, /short match report/);
      assert.doesNotMatch(body, /result is submitted|outstanding/);
    }
  });
}

test('knockout emails still ask for the result', () => {
  const { html, text } = bodyFor('deadline_day', { ...details, stage: 'knockout' });
  for (const body of [html, text]) {
    assert.match(body, /result is submitted through My Matches/);
    assert.doesNotMatch(body, /match report/);
  }
});
