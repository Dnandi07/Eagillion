# Eagillion

A daily Boston College trivia game, inspired by Krillion. Seven prompts, 25 seconds each: the rarer your answer, the higher your eagle flies.

- `index.html` is the game.
- `questions.json` holds the questions, accepted answers and secret answers (spoilers). The leaderboard database copies it every few minutes.
- `supabase/supabase-js-2.119.2.js` is the unmodified Supabase browser library (MIT license).
- `supabase/setup.sql` builds the leaderboard database. It contains no secret keys, and none should ever be added here.

When adding questions, append them to `questions` and add a `rotation` entry with the new count, starting on a future day, so nobody's game changes mid-day.

Unofficial fan project. Not affiliated with Boston College or Krillion.
