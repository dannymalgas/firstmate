# The fleet status board

A page you open on any browser - phone included - that shows what every project is doing and lets you answer whatever is waiting on you, without opening a conversation.
It is read-and-answer only: starting work, changing direction, steering something in progress, and approving a merge all stay in the conversation with firstmate, covered below.

## Getting it running

From inside your firstmate folder, run:

```sh
bin/fm-board.sh
```

It needs Node, which firstmate already requires for everything else, so nothing new to install.
It prints two lines: a confirmation that it is up, and a link to open, something like `http://127.0.0.1:4756/?token=...`.
Open that exact link in a browser on the same machine.
The trailing `token=...` is a real credential baked into the link - it is what lets the page in at all, reading or answering - so treat it like a password and do not paste it somewhere public.
Open it once per device or browser and it is remembered after that; a second phone or a different browser needs the same link again.

**Reaching it from your phone** works today only if the phone can reach the machine the board is running on - the same private network, or a tunnel you set up yourself.
Add `--bind 0.0.0.0` to make it listen beyond just that machine, and the printed link will use the machine's network address instead of `localhost`.
Do that only on a network you trust: the board speaks plain unencrypted HTTP with that credential sitting in the link, so on a shared or untrusted network the credential and everything the board shows you - project names, decision text, PR links - cross the wire in the clear, and anyone who picks that link up gets exactly the same read-and-answer access you have.
A tunnel that reaches it from anywhere is not something firstmate sets up for you yet.

**You do not need a conversation open with firstmate to read the board, or to answer anything already sitting on it as an answerable card.**
It reads the same durable records firstmate itself reads, straight off disk, and keeps itself current on its own - checking for changes every few seconds and picking up anything new within moments, so you never need to reload the page.
The one place this matters is the question card: your answer reaches that piece of work only while it is still actively running, and if it has gone quiet the board says so plainly rather than pretending your answer landed.
Hands-on jobs and decisions work differently - both are answered into a durable record, so the work that raised them does not have to still be running.
A hands-on job can always be cleared on that basis.
A decision needs one thing more: at least one other live piece of work still depending on it, for the board to route your answer to.
If none is left, the board says plainly that it cannot be closed from here, and that one goes to the conversation instead.

The exception to all of the above is a hands-on job that firstmate has not finished turning into an answerable card yet - see "being recorded" under Needs you below.
That step is firstmate's own live conversation's to do, so a brand-new hands-on job is the one thing on the board that does wait on a running session.

**Closing the terminal window you started it from does not stop the board** - it keeps running and stays reachable at the same link, so you do not have to leave that window open.
Stopping it is something you do deliberately: Ctrl-C in that terminal while it is still open, or kill the `fm-board.mjs` process afterwards.
Running the command again while a board is already up just tells you so, rather than starting a second copy.

## The board and the conversation, together

Think of these as a pair, not two ways to do the same thing.

The board is where you **see** what is going on and **answer** what is specifically waiting on you: a question, a hands-on job, or a PR waiting on your approval.
The conversation with firstmate is where you **direct** things: asking for new work, changing your mind about something already running, or telling it to actually merge a ready PR.
The board deliberately cannot do any of that - not because it forgot, but because a mis-tap on a phone should never be the thing that redirects real work or lands code.

This holds even when you are away from your desk.
The same conversation with firstmate that you use from your computer is also reachable from your phone, through Claude Code's mobile app and its remote control feature, which reaches this same session.
So on the move, the pair still works exactly the same way: open the board to see what is going on and clear anything waiting on you, then use that same phone-reachable conversation for everything else - starting something new, redirecting work in progress, or saying "go ahead and merge that."
How to connect the app to the session is covered in Claude Code's own instructions, not here.

## Reading the screen

Top to bottom, every time:

```
Fleet status                    <- says "Refreshing..." while it re-checks
[ a banner appears here only when something about the read below can't be trusted ]

Needs you
  <cards for anything waiting on you, oldest first, or "Nothing needs you">

Projects
  <one row per project, always shown, even the quiet ones>

What changed
  <a short recent-history strip, or "Nothing yet">
```

### Needs you

Everything currently waiting on you, opened up in full - never a second tap required to see what it actually wants.
Each card carries a waiting time counted in whole days, and the longest-waiting one sits at the top.
That figure is usually the day the underlying work entered the queue, not the moment that particular question was raised - the best signal the records actually carry, just coarser than it looks, and covered again under "When the board isn't sure".
You will see one of these shapes:

- **Question / Decision needed** - a question with a box for you to type your answer.
- **Hands-on job** - what to go do by hand (provide something, click through a console, whatever it is), with a single "I've done this" button.
  A "Hands-on job - being recorded" version can appear first, with no button yet - the durable record that the button closes does not exist for it yet.
  Writing that record is firstmate's own live conversation's job, so the card becomes the full one once firstmate has done it, and with no firstmate session running it can sit in this button-less form with no set timeframe.
- **Waiting for your approval** - a PR opened for something built here, shown as a link to open, never a button - the board does not claim its checks have passed, only that it is open and waiting on you; open the link to see where it actually stands.

When there is nothing here, it says **"Nothing needs you"** - but only when the board is confident that read is both current and complete.
See "When the board isn't sure" below for what it says instead when it can't promise that.

### Projects

One row per known project, always present, even a project with nothing happening right now.
Each row shows the project's name, its one-line reason it matters (when one is set), and what is going on: a title plus one of six words, a count when more than one thing is running at once (check Needs you or ask in the conversation for which), or **"Nothing running"**, dimmed, for a quiet project.
Live work that has not been tagged to a known project yet shows up under a plain **"Unclassified work"** row instead of disappearing - worth a mention in the conversation, not something to act on here.

The six words, in plain terms:

| On screen | Means |
|---|---|
| **Needs you** | You are the one it is waiting on - see Needs you above. |
| **Building** | Actively being worked on right now. |
| **Checking** | Written, and being checked over before anything ships. |
| **Waiting on something else** | Paused on something outside firstmate's control that should clear by itself - not stuck. |
| **Stopped** | Something broke; it is firstmate's to pick up rather than yours to fix, but you would want to know. |
| **Landed** | Finished and shipped. |

"Landed" belongs to What changed, below: a project row never shows it, because the moment something actually ships, it moves down to that strip instead of staying in the live list.
A row can also read **"Can't tell right now"** - that is the board admitting it lost track of that one thing, not a seventh status.

### What changed

A short strip of recent history below the projects: finished work and closed decisions or jobs, most recent first, each dated.
It says "Nothing yet" when there is none.
This is a rear-view mirror - there is nothing to act on here.

## What you can do from the board

Every one of these goes through the same guarded path firstmate itself uses, so nothing here is a shortcut around firstmate's own rules.

- **Answer a question, or send a decision** - type your answer, tap Send.
  Before it actually goes anywhere, the board shows you back exactly what you typed and asks **"Send exactly this?"** - you confirm or cancel.
  This is the only confirm step on the board, and it exists specifically to catch a phone typo before it reaches real work.
  A decision also needs work still waiting on it for the board to route the answer to; if none is left, it tells you it cannot be closed from here and sends nothing, and your text stays in the box.
- **Mark a hands-on job done** - tap **"I've done this."**
  This sends immediately, with no confirm step, because there is no text to double-check - it is one plain fact you are stating.
  It is irreversible from the board itself: there is no undo button here, only the conversation if you need to revisit it.
- **Open the PR waiting on you** - tap the link.
  This only opens the PR in your browser; nothing on the board changes and nothing is sent.
  Approving it happens the normal way, in the conversation (see below) - the board offers a link on purpose, never a button, so a mis-tap here can never be what lands code.

If a send fails for any reason - the connection drops, the piece of work it was headed to has gone quiet, whatever - the board says so in plain words and leaves exactly what you typed sitting in the box.
Follow what that specific message tells you rather than assuming a second try is safe - one of them says outright not to send it again, because it could not confirm whether the first one was already recorded.
It never tells you something went through when it cannot actually confirm that it did.

## What stays in the conversation

The board cannot start new work, redirect work already running, send anything beyond a plain reply to a specific waiting question, or merge anything.
Bring these to the conversation instead, on your computer or from your phone:

- "Start on the login redesign next."
- "Actually hold off on the payments work - priorities changed."
- "Go ahead and merge that PR."
- "Also make it cover the mobile case."

## When the board isn't sure

Three places the board deliberately chooses not to guess, all because a wrong reassurance is worse than an honest gap:

- **A card's waiting time is the age of the work, not of the question.**
  Nothing in the records timestamps the moment a question was raised, so a card counts whole days from the day its underlying work entered the queue, and reads "waiting time unknown" when even that date is missing.
  Card order follows the same figure, so the top of Needs you is the oldest piece of work waiting on you, which is not always the question that has sat longest.
- **It will never call a PR "green" or ready to merge.**
  Today's records do not actually carry whether a PR's checks passed, so a card only ever says a PR is waiting for your approval and points you at the PR itself, where the real answer is one tap away.
- **It withholds "Nothing needs you"** - showing the banner instead - whenever it cannot be sure its own read is both current and complete, for reasons like these: its most recent attempt to reach the fleet did not succeed, its last good read of the fleet is getting old, one piece of work's status is unclear, something waiting on you arrived in a shape it does not know how to show yet, live work it cannot tie to any project, a linked second mate could not be reached, or the page itself lost its connection to the board.
  The banner always names the actual reason, so read it rather than working out which one applies.
  In nearly every case the rest of the board still renders normally and only that one reassurance is held back, because that sentence's entire value is not having to double-check it.
  The exception is before the board has completed its first read of the fleet, normally just the first moments after you start it: there is nothing to show yet, so the page stays empty under the banner until that read lands.
  When you see the banner, treat the rest of the page as the best available read, and use the conversation if you need a definitive answer right now.

## More detail

This page covers using the board day to day.
For exact commands, flags, and the design behind it, see `bin/fm-board.sh --help` and [`docs/enhancements/01-fleet-status-board-spec.md`](enhancements/01-fleet-status-board-spec.md).
