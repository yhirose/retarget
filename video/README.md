# The Retarget videos

What the introduction and how-to videos are made from, in English and Japanese. The finished videos are on YouTube:

| | English | Japanese |
|---|---|---|
| Introduction | [kpfnBIKcO-c](https://youtu.be/kpfnBIKcO-c) | [F_MfVHkDbY4](https://youtu.be/F_MfVHkDbY4) |
| How-to | [SQADjihHOS4](https://youtu.be/SQADjihHOS4) | [eAoJnUVjs_Q](https://youtu.be/eAoJnUVjs_Q) |

`video.html` draws every frame, and holds the text in both languages. `music.kau` is the music.

## Making a video

You need a Mac with Google Chrome, Node.js 22 or later, ffmpeg, and `kauai`, which comes with [Culebra](https://github.com/yhirose/culebra).

```sh
node render.mjs intro video retarget-intro-silent.mp4   # intro, howto, intro-ja or howto-ja
bash music.sh intro                                     # adds the music: retarget-intro.mp4
```

To look at single frames, here at 3 and 10 seconds:

```sh
node render.mjs intro still 3 10                        # stills/*.jpg
bash sheet.sh sheet.jpg stills/*.jpg                    # side by side
```

The thumbnail is the video's opening, once it is drawn:

```sh
node render.mjs intro thumb thumbnail-intro.jpg         # and the other three
```

The `.mp4` files are not in the repository.

## Music

The music (`music.kau`) is from my game Flight Break. It is not covered by this repository's MIT license: please don't reuse it elsewhere.

Alto saxophone sound derived from recordings by [DieRechnug](https://freesound.org/people/DieRechnug/): "autumn leaves 1" to "6", [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), and "sax solo dry", CC0. Modified.
