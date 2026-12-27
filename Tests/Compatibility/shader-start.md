# Measure a game's first start

A game's first start can show nothing new for many seconds while the Mac compiles its shaders. This recipe measures that time for `3d-militia` and two Unity titles, with the engine's `--parallel-pipelines` switch off and on. It needs no window: the engine's control socket and `adb` are enough.

[The engine guide](../../Tools/Engine/README.md#shaders-at-a-first-start) says where the time goes and what the switch changes.

## What you need

- An engine and a renderer built from the same checkout, with [engine patch 0079](../../Tools/Engine/patches/0079-add-a-switch-for-pipelines-made-at-once.patch), gfxstream patch 0008 and MoltenVK patch 0002. Renderers before gfxstream patch 0008 ignore the flag.
- A disposable development image with adb enabled. Start it with `avo-vmm-dev` and `--gpu gfxstream`.
- `adb` connected to that guest, as `SERIAL`. The release test starter cannot forward adb.
- `RUNTIME`, the folder with `control.sock`.
- The packages, fetched and checked with [fetch.py](fetch.py) into a folder outside the checkout, and installed:

  ```sh
  python3 -B Tests/Compatibility/fetch.py --cache-dir "$CACHE" --apps 3d-militia,voxel-game,burrowbay
  for apk in "$CACHE"/3d-militia.apk "$CACHE"/voxel-game.apk "$CACHE"/burrowbay.apk; do
      adb -s "$SERIAL" install "$apk"
  done
  ```

  `fetch.py` prints where it put each file. Use those paths if they differ. Start each game once by hand and answer its first-run questions, then clear its data as the cold state below says, so that no prompt lands in a measurement.

**Use `--parallel-pipelines` in a lab only.** If the engine crashes, hangs or draws the wrong picture, keep the log and record which run failed.

Give the engine a cache folder of its own for the whole session, so the measurements leave your everyday cache alone:

```sh
export AVO_GPU_CACHE_DIR=/private/tmp/emulatte-shader-lab
```

## Three lines in the engine's log

Look for these in the engine's output after each run.

| Line | It means |
| --- | --- |
| `[gpu] --parallel-pipelines: …` | The engine took the flag |
| `[gpu] pipelines of several guest threads are made at once (AVO_PARALLEL_PIPELINES=1)` | The renderer took it too. It comes with the first pipeline. If it never comes with the flag on, the renderer is older than patch 0008, and the run measures nothing new |
| `[gpu 12:01:02] making pipelines for 3.0 s so far (41 made): …` | Pipelines have been made for three seconds without a pause of more than a second. It comes again for every five seconds more. This is the stall, named |

## Cache states

A start is fast or slow by what is cached, in two places.

| State | The Mac's Metal cache | The game's own data in Android | How to reach it |
| --- | --- | --- | --- |
| Cold | Empty | Empty | Stop the engine. Remove the folder `$AVO_GPU_CACHE_DIR`. Start the engine. Run `adb -s "$SERIAL" shell pm clear PACKAGE` |
| Metal cache removed | Empty | Kept | Stop the engine. Remove the folder `$AVO_GPU_CACHE_DIR`. Start the engine |
| Warm | Kept | Kept | Stop the engine and start it again. Change nothing else |

Remove the folder only while no engine runs. Metal keeps its files open.

A warm run only counts after a cold or a removed run of the same game with the same switch has finished and the game has reached its menu.

## One run

1. Bring the instance into the cache state you want, with the switch off or on: start the engine without or with `--parallel-pipelines`.
2. Wait until Android is unlocked and idle. Make sure the game is not running:

   ```sh
   adb -s "$SERIAL" shell am force-stop PACKAGE
   ```

3. Start the CPU samples in a second terminal. They go on until you stop them with Ctrl-C.

   ```sh
   while true; do date +%T; ps -A -o pid=,time=,rss=,comm= | grep -E 'avo-vmm|MTLCompilerService'; sleep 1; done > cpu-RUN.txt
   ```

   `time` is the CPU time a process has used since it began, in minutes and seconds. Do not use `pcpu`: on macOS it is an average that fades, and lags a burst by seconds. For any stretch, take each process's `time` at its end minus its `time` at its start, and divide by the stretch's length. The result is in cores: 1.0 is one core busy throughout. Add the `MTLCompilerService` processes together for the compiler, and work out the engine's beside it. A compiler process that appears or goes during the stretch counts from or to 0. `rss` is the memory in use, in KiB: note the engine's highest. For the engine's threads one by one, run `ps -M -p PID` a few times during the stall. A per-core reading needs `sudo powermetrics --samplers cpu_power -i 1000`. Use it if you may.

4. Launch the game and time its frames:

   ```sh
   python3 -B Tests/Compatibility/first_frames.py --runtime "$RUNTIME" --display 0 --seconds 90 \
       -- adb -s "$SERIAL" shell monkey -p PACKAGE -c android.intent.category.LAUNCHER 1
   ```

   It prints one line, for example `{"display": 0, "seconds": 90, "frames": 2114, "first": 0.61, "gaps": [[1.9, 26.7, 24.8], [31.2, null, 58.8]]}`. Each gap is a time of more than a second without a changed frame: when it began, when it ended, and how long it was, in seconds from the launch. A gap that ends in `null` ran to the end of the window.

5. Stop the CPU samples. Save the JSON line, the CPU file and the engine's log of this run under one name.

**Pick the compiler's gap by the log, not by its length.** The tool cannot tell a menu that stands still from a display that waits for the compiler. Both send no frames, and a still menu is often the longest gap of all. The stall is the gap in which the engine's log has its `making pipelines` lines and the compiler's CPU time rises. Its length is the number to compare. If no gap has such lines, the game compiled little, and the number is 0.

## The runs

Packages: `3d-militia` is `com.ironmilitia.game`, `voxel-game` is `com.SV.VoxelGame`, `burrowbay` is `com.lotnine.burrowbay`.

| Game | States | Switch | Repeats |
| --- | --- | --- | --- |
| `3d-militia` | Cold, Metal cache removed, warm | Off, on | 3 each |
| `voxel-game` | Cold, warm | Off, on | 2 each |
| `burrowbay` | Cold, warm | Off, on | 2 each |

Alternate off and on rather than doing all of one first, so that a Mac that warms up or gets busy does not favour either.

For each run, note:

- the compiler's gap from the JSON line: when it began, when it ended and how long it was;
- the compiler's cores and the engine's cores over that gap, from the CPU times, and the engine's highest `rss`;
- the last `making pipelines for … s so far (N made)` line;
- whether the game's picture looked right at the end. Look once with a window or `snapshot` if you can.

## What counts

- **A gain:** with the switch on, the compiler's gap of `3d-militia` cold falls by more than the spread of its three repeats with the switch off, and the compiler's cores go above one.
- **No gain:** the gap is the same and the compiler stays at one core. Then the game makes its pipelines on one thread, or the time is spent where the switch does not reach. The section on the driver tells which.
- **Nothing worse:** the Unity titles' numbers with the switch on stay within the spread of their runs with it off, cold and warm.
- **Stop and report** if, with the switch on, a game draws wrongly, the engine ends, or `gpu stalled` appears where it did not before. Keep the log.

## More runs, for what the switch could break

These look for faults and not for speed. Do them with the switch on, after the table.

| Run | What to watch |
| --- | --- |
| The switch on, with `MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION=0` in the engine's environment, `3d-militia` cold, three times | The compiler's gap and cores. The engine leaves a value it finds alone, so this run has the renderer's half of the switch without MoltenVK's. It tells the two changes apart |
| Twenty cold starts of `3d-militia` in a row | Count crashes, hangs and rendering errors |
| Ten cold starts each of two games that use only OpenGL ES, which reaches the Mac through ANGLE: `ball2box` (`com.simondalvai.ball2box`) and `jetbrawl` (`com.nikhilbhatt.jetbrawl`) | The same. ANGLE makes its pipelines its own way |
| `3d-militia` cold, and `adb shell am force-stop` it five seconds into the compiler's gap. Start it again at once. Five times | The second start reaches its menu, and the engine goes on. The log of the first start ends cleanly |
| `3d-militia` cold while a second app plays sound and draws on another display | The sound does not break up, and the second app's frames keep coming: run `first_frames.py` on its display at the same time and look for gaps that are not there with the switch off |
| The engine's `rss` over a cold start, off and on | The highest value, and whether it comes back down afterwards |

## Where the time goes inside the driver

Do this once for `3d-militia` cold, with the switch off and again with it on. It is a separate pair of runs: the extra logging slows the start, so its `stall` does not go into the table.

Start the engine with MoltenVK's own timing in the environment:

```sh
export MVK_CONFIG_PERFORMANCE_TRACKING=1 MVK_CONFIG_ACTIVITY_PERFORMANCE_LOGGING_STYLE=1
```

MoltenVK then writes a line to the engine's log after each step, with the step's average, its latest time and how often it ran. Three steps matter. Take each one's last line, and multiply `avg` by `count` for its total.

| Line begins with | The step |
| --- | --- |
| `Convert SPIR-V to MSL source code` | MoltenVK translates the shader. It runs in the engine |
| `Compile MSL into a MTLLibrary` | Metal's compiler, first half |
| `Compile MTLFunctions into a pipeline` | Metal's compiler, second half |

With the switch on, MoltenVK still does the first two steps one at a time for pipelines that share a pipeline cache, and Godot uses one. Only the third runs side by side. So if the first two hold most of the time, the switch cannot gain much, and that is worth knowing before anyone changes MoltenVK.

Unset the two variables again for the table's runs.
