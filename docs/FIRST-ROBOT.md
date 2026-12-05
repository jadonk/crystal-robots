# Write your first robot

*Draft for test readers, December 2026. Please tell us where it lets you down.*

crystal-robots is a game where you write a short program that drives a robot
tank around a square arena, 1000 meters on each side. Your robot fights other
robots; the last one still running wins, and if more than one is still running
when time is up, nobody wins.

## Open the game

Open <https://jadonk.github.io/crystal-robots/editor/> in a web browser on a
computer. Nothing to install: the game runs inside the page. Wait until the
line near the top says **Ready.**

The page has three parts, top to bottom: a robot picker (**Start from**), a
big text box where you write, and **Fight** at the bottom.

## Type in a robot

1. At the top, the **Start from** list holds ready-made robots. Pick any of
   them and press **Fork into the editor**. That copies its program into the
   big text box, replacing whatever was there.
2. Delete everything in the text box and type this instead (the lines are in
   Crystal, the programming language the game uses):

   ```crystal
   # Spinner: turn the scanner in a circle and fire at what it finds
   main("Spinner") do
     angle = 0
     while true
       range = scan(angle, 10)
       if range > 0
         cannon(angle, range)
       end
       angle = (angle + 10) % 360
     end
   end
   ```

   Just under the text box is a space for problems, such as a misspelled
   name, each with its line number. When that space stays blank, your robot
   is ready to fight.
3. At the bottom, under **Fight**, set **Opponent 1** to **rabbit** (a
   ready-made robot that runs around at random), then press **Fight**. The
   replay appears below the button. Spinner should win.

   If it doesn't, check your typing against the box above, line by line.

## What the robot does

- `main("Spinner") do ... end` is the robot's program; `while true ... end`
  repeats the lines inside it for the whole fight.
- `angle` is the direction Spinner looks in, in degrees: 0 is east (to the
  right), 90 is north (up the screen).
- `scan(angle, 10)` looks in that direction, 10 degrees either side. It gives
  back how far away the nearest robot is, in meters, or 0 if it sees nothing.
- `cannon(angle, range)` fires a shell that explodes that many meters away. A
  shell can reach 700 meters at most.
- `angle = (angle + 10) % 360` turns 10 degrees for the next look; `%` is the
  remainder, so after 350 comes 0 again.

The **Cheat sheet** beside the text box lists every command a robot can use.

## What to change first

1. Change Opponent 1 to **target**, a robot that never moves, and fight
   again. Nobody wins. Why? (A hint: compare how far a shell reaches with the
   size of the arena.)
2. Make Spinner move. Add `drive(45, 50)` on the line after `angle = 0`. It
   sets off northeast (45 degrees) at 50 percent of top speed. What happens
   when it reaches a wall?
3. Try `scan(angle, 5)` for a narrower look, or turn by 20 degrees instead of
   10. Does Spinner beat Rabbit sooner or later?

## Three questions for you

Please send short answers to whoever gave you this page:

1. **Did it run?** Did your robot fight, and did Spinner beat Rabbit?
2. **Where did you get stuck?** The first place you were unsure what to do or
   what something meant, even for a moment.
3. **What did you expect to happen** that didn't, at any step?
