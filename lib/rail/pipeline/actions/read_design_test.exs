defmodule Rail.Pipeline.Actions.ReadDesignTest do
  use Rail.DataCase, async: true

  alias Rail.Issues
  alias Rail.Pipeline

  setup %{project: project} do
    {:ok, issue} = Issues.create_issue(system_scope(), project, %{title: "Issue", description: "Read Design"})
    {:ok, task} = Pipeline.create_task(issue, :plan)
    %{task: task, dir: Path.join(task.scratch_path, "design")}
  end

  test "no option saved is no design", %{task: task} do
    assert Pipeline.read_design(task) == nil
  end

  test "reads each option in the order saved, with where its page and screenshot are in the pod", %{
    task: task,
    dir: dir
  } do
    put_design(task, [
      %{
        key: "cards",
        title: " Cards ",
        summary: " Big tiles. ",
        good_at: ["Easy to scan", " "],
        costs: ["Few per screen"],
        assumptions: " Twelve per page. "
      },
      %{key: "table", title: "Table", summary: "Rows."}
    ])

    html_path = Path.join(dir, "cards.html")
    screenshot_path = Path.join(dir, "cards.png")

    assert %{
             picked: nil,
             picked_at: nil,
             options: [
               %{
                 key: "cards",
                 title: "Cards",
                 summary: "Big tiles.",
                 good_at: ["Easy to scan"],
                 costs: ["Few per screen"],
                 assumptions: "Twelve per page.",
                 html_path: ^html_path,
                 screenshot_path: ^screenshot_path
               },
               %{key: "table", title: "Table", summary: "Rows.", good_at: [], costs: [], assumptions: ""}
             ]
           } = Pipeline.read_design(task)
  end

  test "an option's page and screenshot versions follow their content", %{task: task} do
    put_design(task, [
      %{key: "cards", title: "Cards", html: "<h1>Cards</h1>", png: "cards"},
      %{key: "again", title: "Again", html: "<h1>Cards</h1>", png: "cards"},
      %{key: "revised", title: "Revised", html: "<h1>Cards, without the links</h1>", png: "revised"}
    ])

    assert %{
             options: [
               %{html_version: html, screenshot_version: shot},
               %{html_version: html, screenshot_version: shot},
               %{html_version: revised_html, screenshot_version: revised_shot}
             ]
           } = Pipeline.read_design(task)

    assert html =~ ~r/\A[\w-]{16}\z/
    refute revised_html == html
    refute revised_shot == shot
  end

  test "says which option was picked, and when", %{task: task} do
    put_design(task, [%{key: "cards", title: "Cards"}, %{key: "table", title: "Table"}],
      picked: "table",
      picked_at: ~U[2030-03-17 17:46:40.000000Z]
    )

    assert %{picked: "table", picked_at: ~U[2030-03-17 17:46:40.000000Z]} = Pipeline.read_design(task)
  end

  test "pairs the nth iOS screen with the nth Android screen, a row a state, and sees a web screen", %{task: task} do
    put_design(task, [
      %{
        key: "cards",
        title: "Cards",
        html: """
        <main data-screen="web">Web</main>
        <div data-screen="ios" data-state=" This month "></div>
        <div data-screen="android" data-state="This month, on Android"></div>
        <section><div data-screen="ios" data-state="No expenses"></div></section>
        """
      }
    ])

    assert %{
             options: [
               %{
                 web: true,
                 rows: [
                   %{state: "This month", ios: "ios-1", android: "android-1"},
                   %{state: "No expenses", ios: "ios-2", android: nil}
                 ]
               }
             ]
           } = Pipeline.read_design(task)
  end

  test "names a row from Android when iOS has no name, and leaves a row with neither unnamed", %{task: task} do
    put_design(task, [
      %{
        key: "cards",
        title: "Cards",
        html: """
        <div data-screen="ios" data-state="  "></div><div data-screen="ios"></div>
        <div data-screen="android" data-state="Empty"></div><div data-screen="android" data-state=""></div>
        <div data-screen="android" data-state="caf\xE9"></div>
        """
      }
    ])

    assert %{
             options: [
               %{
                 web: false,
                 rows: [
                   %{state: "Empty", ios: "ios-1", android: "android-1"},
                   %{state: nil, ios: "ios-2", android: "android-2"},
                   %{state: "caf�", ios: nil, android: "android-3"}
                 ]
               }
             ]
           } = Pipeline.read_design(task)
  end

  test "counts a mark only where the browser would, with its value exactly", %{task: task} do
    put_design(task, [
      %{
        key: "cards",
        title: "Cards",
        html: """
        <template><div data-screen="ios"></div><div data-screen="web"></div></template>
        <!-- <div data-screen="android"></div> -->
        <div data-screen="IOS"></div><div data-screen="ios-mini"></div><div data-screen=" web"></div>
        <div data-screen="android" data-state="#{String.duplicate("a", 200)}"></div>
        """
      }
    ])

    long = String.duplicate("a", 120)

    assert %{options: [%{web: false, rows: [%{state: ^long, ios: nil, android: "android-1"}]}]} =
             Pipeline.read_design(task)
  end

  test "an unmarked page and a page that is no HTML have no screens, and rows stop at 20", %{task: task} do
    put_design(task, [
      %{key: "plain", title: "Plain", html: "<h1>Cards</h1>"},
      %{key: "bytes", title: "Bytes", html: <<0, 255, 1, 254>>},
      %{key: "many", title: "Many", html: String.duplicate(~s(<div data-screen="ios"></div>), 25)}
    ])

    assert %{
             options: [
               %{key: "plain", web: false, rows: []},
               %{key: "bytes", web: false, rows: []},
               %{key: "many", rows: many}
             ]
           } = Pipeline.read_design(task)

    assert length(many) == 20
  end
end
