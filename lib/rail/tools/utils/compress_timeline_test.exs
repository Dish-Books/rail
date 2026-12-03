defmodule Rail.Tools.Utils.CompressTimelineTest do
  use ExUnit.Case, async: true

  import Rail.Tools.Utils.CompressTimeline

  test "a page that keeps changing plays at the speed it changed, and ends a second after its last frame" do
    frames = [%{file: "a.jpg", at_ms: 0}, %{file: "b.jpg", at_ms: 400}, %{file: "c.jpg", at_ms: 900}]

    assert {[%{hold_ms: 400}, %{hold_ms: 500}, %{hold_ms: 1_000}], []} = compress_timeline(frames, [])
  end

  test "a page nothing happened on is held for a second, not forty" do
    frames = [%{file: "a.jpg", at_ms: 0}, %{file: "b.jpg", at_ms: 43_400}]

    assert {[%{file: "a.jpg", hold_ms: 1_000}, %{file: "b.jpg", hold_ms: 1_000}], []} =
             compress_timeline(frames, [])
  end

  test "a still frame holds no longer than a second while a caption is up" do
    frames = [%{file: "a.jpg", at_ms: 0}, %{file: "b.jpg", at_ms: 8_000}, %{file: "c.jpg", at_ms: 9_000}]

    assert {[%{hold_ms: 1_000}, %{hold_ms: 1_000}, %{hold_ms: 325}], [125]} =
             compress_timeline(frames, [{1_000, 1_200}])
  end

  test "a caption lands where its moment went in the squeezed video" do
    frames = [%{file: "a.jpg", at_ms: 0}, %{file: "b.jpg", at_ms: 10_000}, %{file: "c.jpg", at_ms: 10_500}]

    assert {_held, [900]} = compress_timeline(frames, [{9_000, 1_200}])
  end

  test "a caption said before the last one could be read holds the picture for the difference only" do
    frames = [%{file: "a.jpg", at_ms: 0}, %{file: "b.jpg", at_ms: 1_000}, %{file: "c.jpg", at_ms: 1_500}]

    assert {[%{hold_ms: 1_000}, %{file: "b.jpg", hold_ms: 1_500}, %{hold_ms: 3_500}], [0, 2_000]} =
             compress_timeline(frames, [{0, 2_000}, {1_000, 3_000}])
  end

  test "a caption said once the one before has been read holds nothing" do
    frames = [%{file: "a.jpg", at_ms: 0}, %{file: "b.jpg", at_ms: 1_000}, %{file: "c.jpg", at_ms: 3_000}]

    assert {[%{hold_ms: 1_000}, %{hold_ms: 1_000}, %{hold_ms: 2_200}], [0, 2_000]} =
             compress_timeline(frames, [{0, 1_200}, {3_000, 1_200}])
  end

  test "captions come back in the order they were given, whatever order they were said in" do
    frames = [%{file: "a.jpg", at_ms: 0}, %{file: "b.jpg", at_ms: 1_000}]

    assert {_held, [3_000, 0]} = compress_timeline(frames, [{500, 2_000}, {0, 3_000}])
  end

  test "frames long after the last caption are cut a second after its reading time" do
    frames = [
      %{file: "a.jpg", at_ms: 0},
      %{file: "b.jpg", at_ms: 500},
      %{file: "c.jpg", at_ms: 4_000},
      %{file: "d.jpg", at_ms: 9_000},
      %{file: "e.jpg", at_ms: 60_000}
    ]

    assert {[
              %{file: "a.jpg", hold_ms: 500},
              %{file: "b.jpg", hold_ms: 1_000},
              %{file: "c.jpg", hold_ms: 1_000},
              %{file: "d.jpg", hold_ms: 700}
            ], [500]} = compress_timeline(frames, [{500, 1_700}])
  end

  test "a page painted long after the last caption is not in the video, and the walkthrough's last page holds" do
    frames = [
      %{file: "walkthrough.jpg", at_ms: 0},
      %{file: "done.jpg", at_ms: 1_000},
      %{file: "triage.jpg", at_ms: 15_200},
      %{file: "settings.jpg", at_ms: 25_000}
    ]

    assert {[%{file: "walkthrough.jpg", hold_ms: 1_000}, %{file: "done.jpg", hold_ms: 3_200}], [2_000]} =
             compress_timeline(frames, [{5_000, 1_200}])
  end

  test "a page painted soon after the last caption stays in the video" do
    frames = [%{file: "form.jpg", at_ms: 0}, %{file: "saved.jpg", at_ms: 2_500}]

    assert {[%{file: "form.jpg", hold_ms: 1_000}, %{file: "saved.jpg", hold_ms: 1_600}], [400]} =
             compress_timeline(frames, [{1_000, 1_200}])
  end

  test "a caption said after the last frame is given the time to be read" do
    frames = [%{file: "a.jpg", at_ms: 0}, %{file: "b.jpg", at_ms: 10_000}]

    assert {[%{hold_ms: 1_000}, %{hold_ms: 5_000}], [2_000]} = compress_timeline(frames, [{15_000, 3_000}])
  end

  test "frames that arrived together hold for nothing rather than something negative" do
    frames = [%{file: "a.jpg", at_ms: 120}, %{file: "b.jpg", at_ms: 120}]

    assert {[%{hold_ms: 0}, %{hold_ms: 1_000}], []} = compress_timeline(frames, [])
  end

  test "a moment before the film lands at its start" do
    frames = [%{file: "a.jpg", at_ms: 1_000}, %{file: "b.jpg", at_ms: 2_000}]

    assert {[%{file: "a.jpg", hold_ms: 2_200}, %{file: "b.jpg", hold_ms: 1_200}], [0, 1_200]} =
             compress_timeline(frames, [{0, 1_200}, {500, 1_200}])
  end
end
