// AppleScript builders for the rip skill's play step, kept apart from rip.mjs so they can be
// compiled in tests and run READ-ONLY against a real library ({ play: false } picks the row and
// reports it without playing).
//
// FILELESS ROWS (2026-12-30). A `file track` whose `location` is missing value is a download whose file
// is gone from disk. MANY STILL PLAY by streaming: the iMac library has 6,700 of them, and dozens of
// songs with no other row have ripped fine, so a fileless row must never be refused up front. But some
// raise Music's modal "original file could not be found / Locate" alert, which blocks the AppleEvent
// and every song after it. So: prefer a row that has its file (or is a `shared track`, which streams),
// fall back to a fileless one, and cancel the alert if it appears (DISMISS_LOCATE_SCRIPT).
//
// refuseFileless (the iMac, from the evening of 2026-12-30): never play a fileless row; answer
// "MISSINGFILE" so the song goes to the other Mac with no alert on screen. In the server log at that
// point such rows had ripped once on the iMac against about 28 failures, and 37 times on the Air.
const IS_FILELESS_HANDLER = `on isFileless(a)
  tell application "Music"
    try
      if (class of a) is file track then return ((location of a) is missing value)
    end try
  end tell
  return false
end isFileless
`;
const REFUSE = '  if my isFileless(t) then return "MISSINGFILE"\n';
export const PLAYABLE_CLAUSE = 'kind is not "" and cloud status is not no longer available';
export const EDITION_TOL_S = 4;
export function editionTolS(expectedSec) { return Math.max(EDITION_TOL_S, expectedSec * 0.02); }

// Output: "UNPLAYABLE" | "MISSINGFILE" (refuseFileless only) | "<duration>|<persistent ID>|retired" | "<duration>|<persistent ID>|ok".
// strictEdition (explicit/clean rips): play exactly the named row or nothing. AppleScript cannot read
// a row's explicit flag, so ANY duplicate swapped in could be the other edition.
export function playByIdScript(pid, { expectedSec = 0, baseTitle = '', strictEdition = false, play = true, refuseFileless = false } = {}) {
  const want = !strictEdition && Number(expectedSec) > 0 ? Number(expectedSec) : 0;
  const tol = want ? editionTolS(want) : 0;
  const swap = strictEdition ? '' : `
    set nm to name of t
    set ar to artist of t
    try
      repeat with a in (every track of library playlist 1 whose name is nm and artist is ar)
        if (kind of a) is not "" and ((cloud status of a) is not no longer available) then
          set da to (duration of a)
          if (da - d0) < ${EDITION_TOL_S} and (d0 - da) < ${EDITION_TOL_S} then
            if not (my isFileless(contents of a)) then
              set picked to contents of a
              exit repeat
            else if spare is missing value then
              set spare to contents of a
            end if
          end if
        end if
      end repeat
    end try`;
  return `${IS_FILELESS_HANDLER}tell application "Music"
  set t to first track of library playlist 1 whose persistent ID is ${JSON.stringify(pid)}
  set d0 to (duration of t)
  set k0 to (kind of t)
  set verdict to "ok"
  if (k0 is "") or (my isFileless(t)) or ((cloud status of t) is no longer available) then
    set picked to missing value
    set spare to missing value${swap}
    -- a fileless row may still stream, so it beats a row that is empty or retired
    if picked is missing value and ((k0 is "") or ((cloud status of t) is no longer available)) then set picked to spare
    if picked is not missing value then
      set t to picked
    else if k0 is "" then
      return "UNPLAYABLE"
    else if (cloud status of t) is no longer available then
      set verdict to "retired"
    end if
  end if
  set want to ${want.toFixed(1)}
  if want > 0 then
    set dd0 to (duration of t) - want
    if dd0 < 0 then set dd0 to -dd0
    if dd0 > ${tol.toFixed(1)} then
      set ar0 to artist of t
      set bt to ${JSON.stringify(baseTitle || '')}
      if bt is "" then set bt to name of t
      set best to ${tol.toFixed(1)}
      try
        repeat with a in (every track of library playlist 1 whose artist is ar0 and (name is bt or name starts with (bt & " (") or name starts with (bt & " [")) and ${PLAYABLE_CLAUSE})
          set da to (duration of a) - want
          if da < 0 then set da to -da
          -- prefer a real file over an HLS stream row on a near-tie (HLS rows have no-op'd play before)
          if (kind of a) is "HLS media" then set da to da + 1
          if (da <= best) and not (my isFileless(contents of a)) then
            set best to da
            set t to contents of a
            set verdict to "ok"
          end if
        end repeat
      end try
    end if
  end if
  set dur to (duration of t)
  set pidOut to (persistent ID of t)
${refuseFileless ? REFUSE : ''}  ${play ? 'play t' : '-- dry: no play'}
  return (dur as text) & "|" & pidOut & "|" & verdict
end tell`;
}

// Output: "NONE" | "<duration>". A fileless row loses to any match that is not fileless.
export function searchPlayScript(artist, title, { expectedSec = 0, play = true, refuseFileless = false } = {}) {
  return `${IS_FILELESS_HANDLER}tell application "Music"
  set matches to (every track of library playlist 1 whose name is ${JSON.stringify(title)} and artist contains ${JSON.stringify(artist)} and ${PLAYABLE_CLAUSE})
  if (count of matches) is 0 then set matches to (every track of library playlist 1 whose name contains ${JSON.stringify(title)} and artist contains ${JSON.stringify(artist)} and ${PLAYABLE_CLAUSE})
  if (count of matches) is 0 then return "NONE"
  set t to missing value
  set spare to missing value
  set want to ${Number(expectedSec) > 0 ? Number(expectedSec).toFixed(1) : '0'}
  set best to 1.0E+9
  set bestSpare to 1.0E+9
  repeat with a in matches
    set dd to 0
    if want > 0 then set dd to (duration of a) - want
    if dd < 0 then set dd to -dd
    if dd < best then
      if not (my isFileless(contents of a)) then
        set best to dd
        set t to contents of a
        if want is 0 then exit repeat
      else if dd < bestSpare then
        set bestSpare to dd
        set spare to contents of a
      end if
    end if
  end repeat
  -- a much closer fileless match is the right EDITION; a live row of another length is not
  if t is missing value or (spare is not missing value and (best - bestSpare) > ${EDITION_TOL_S}) then set t to spare
  set dur to (duration of t)
${refuseFileless ? REFUSE : ''}  ${play ? 'play t' : '-- dry: no play'}
  return dur as text
end tell`;
}

// Cancel Music's missing-file alert, and ONLY that alert (matched on its text): any other dialog
// (sign-in, update) is left for a person. Output: "DISMISSED" | "OTHER" | "NONE".
// Needs Accessibility; without it osascript errors and the caller treats the alert as not cleared.
export const DISMISS_LOCATE_SCRIPT = `tell application "System Events" to tell process "Music"
  set found to "NONE"
  set boxes to {}
  repeat with w in windows
    if (subrole of w) is "AXDialog" and (exists button "Cancel" of w) then set end of boxes to contents of w
    repeat with s in sheets of w
      set end of boxes to contents of s
    end repeat
  end repeat
  repeat with b in boxes
    set found to "OTHER"
    set txt to ""
    repeat with x in static texts of b
      try
        set txt to txt & " " & (value of x)
      end try
    end repeat
    if txt contains "original file could not be found" and (exists button "Cancel" of b) then
      click button "Cancel" of b
      return "DISMISSED"
    end if
  end repeat
  return found
end tell`;

// How many blocking dialogs Music has up: sheets, plus the missing-file alert when it is a stand-alone
// window. Other stand-alone windows (progress, sign-in) are not counted: this check pauses the Mac.
export const COUNT_DIALOGS_SCRIPT = `tell application "System Events" to tell process "Music"
  set n to 0
  repeat with w in windows
    set n to n + (count of sheets of w)
    if (subrole of w) is "AXDialog" then
      repeat with x in static texts of w
        try
          if (value of x) contains "original file could not be found" then
            set n to n + 1
            exit repeat
          end if
        end try
      end repeat
    end if
  end repeat
  return n as text
end tell`;
