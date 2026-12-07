defmodule Rail.Mcp.Utils.McpTools do
  @moduledoc """
  The tools Rail serves itself, and which stage is offered each of them.

  Unlike everything else the proxy serves, these have no upstream, no account and
  nothing forwarded: Rail runs them. This module is only the register - what they
  are called, what they take, and who may call them - and
  `Rail.Mcp.Actions.CallRunTool` is what runs them. A name that is not on a run's
  list is a name to forward, so this is also the gate.

  Four registers, because Plan, Review's explorers, its demo recorder and the
  engineer drive the same browser for different reasons. `@browser_tools` is the
  browser itself and belongs to none of them: Plan drives it to see the screens a
  change touches as they render, so its design options are drawn from the app
  rather than from memory of its code, an explorer to find out whether the change
  works, the recorder to show that it does, and the engineer to retake the
  screenshots the repository commits, such as a help center's, and the page does
  not care which. Rail holds it, so it can keep the session alive between calls,
  film and stream it, and take it down when the turn ends. Every other stage reads
  code, and a browser would be a thing to get lost in.

  Rail does not drive it. `browser_connect` hands the agent its tab's DevTools
  address and a driver, and the agent writes and runs its own scripts against
  it - as many steps to a script as it likes, with anything CDP can do. What
  Rail keeps is what only Rail can do: open the tab, watch it, and say what the
  browser complained about.

  The agent never starts the browser and never names a file Rail serves. Any
  tool opens the tab if it is not open, a screenshot is described rather than
  located, and a file a finding cites is copied into the finding's own folder -
  so nothing arriving from a model becomes a served path, and there is no way to
  leave a tab behind by forgetting the last instruction: `browser_close` frees a
  browser's place early, and Rail closes it anyway when the subagent that opened
  it returns, and whatever is left when the turn ends.

  `@qa_tools` are about a pass rather than a page. `qa_plan` writes the checklist
  before anything is opened, `qa_check` marks a row off as it is reached,
  `qa_shot` saves a picture for a finding to cite, `save_screen` saves a screen
  state's picture for HEAD's commit and the round, and `carry_screen` carries an
  untouched state's picture into the round. None of them opens a browser of its own.

  Every stage hands its output over through save tools of its own, checked when
  called. The Review lead's subagents inherit its tools, so the one register is
  theirs too: that only the lead saves a finding is its brief's rule.

  `@question_tools` are how a lead asks the human: the round it asks in a turn is shown when the turn ends.

  `@learnings_tools` are the curator's on a task: `save_learning_proposal` proposes a rule change from it, or
  revises one of its own still pending.

  `@knowledge_tools` are offered to every role: `knowledge_search` reads the
  rules the project has learned, which no stage should have to guess at.

  `@issue_tools` are offered to every role too: `search_issues` finds the project's
  tickets by meaning, and `get_issue` opens one, so no agent drafts what is already tracked.

  `@support_tools` are Plan's: `support_read` reads the support conversation the issue was created from, which the
  issue references rather than copies.

  `@demo_tools` are about a recording. `demo_start` is the camera, and it is the
  agent's to switch on: a run filmed from its first call to its last is a film of
  an agent working out how the application behaves, which is not the demo. So the
  rehearsal happens off camera and the take is what gets recorded. `demo_say` is
  how the agent narrates what it is about to do, stamped against the recording's
  own clock so the caption is up while the thing happens. `demo_cut` marks where
  setup between beats starts, so the voiced video leaves it out.
  """

  alias Rail.Learnings.Schemas.Learning
  alias Rail.Learnings.Schemas.LearningProposal
  alias Rail.Roles.Schemas.Role

  @browser %{
    "type" => "string",
    "description" =>
      "Which of your browsers, by the name you gave it in browser_connect, such as `explorer-1` or `demo`; " <>
        "a name it never opened is refused."
  }

  @width %{
    "type" => "integer",
    "minimum" => 320,
    "maximum" => 1920,
    "description" =>
      "The viewport width to take the picture at, from 320 to 1920. A script's resize is gone once the script " <>
        "closes, so a narrow picture is taken by passing its width here. Left out, it is the tab's own 1920. " <>
        "Afterwards the tab is back at its own width, so a script holding a resize has to set it again."
  }

  @browser_tools [
    %{
      "name" => "browser_connect",
      "description" =>
        "Get your tab in Rail's headless Chrome and the driver to drive it with. Returns the tab's " <>
          "DevTools websocket and the path of `driver.mjs`, a zero-dependency Node module: " <>
          "`openBrowser(url)` gives you click, hover, scroll, type, press, select, typeDate, upload, " <>
          "goto, evaluate, expect, until, text, shot, resize and drainProblems. Its clicks, key presses " <>
          "and scrolls are trusted input events, so LiveView sees what a person's would produce and a " <>
          "demo shows each as an action: scroll with `scroll`, never `evaluate`. Write a script per check and run " <>
          "it with `node`; the tab stays where each script leaves it, signed in. Rail watches the " <>
          "same tab, so the panel and a demo recording show what you do. Each `browser` name is a " <>
          "context and tab of its own; the first call for a name signs it in as a fresh account the " <>
          "project's seed makes for it, when the project has one, and says who. Call it again with the " <>
          "same name if the address stops answering or after Rail restarts: you get the same tab back, " <>
          "where you left it and signed in as the same account. A tab Chrome lost is opened again, " <>
          "signed in as a new account, and the answer says so. A task holds only so many browsers at " <>
          "once, and a call for one more waits for another to close: call browser_close when you are " <>
          "done with yours. Rail closes any left open when the subagent that opened it returns.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "browser" => %{
            "type" => "string",
            "description" =>
              "A name for this browser, a few letters, digits, spaces or dashes. Leave it out: yours is named for " <>
                "your part, `plan`, `qa`, `screens`, `demo` or `engineer`, and another name is another browser signed in as another account."
          },
          "account" => %{
            "type" => "string",
            "enum" => ["fresh", "bare"],
            "description" =>
              "`fresh`, the default, signs a new browser in as a new account. `bare` opens it with nobody " <>
                "signed in and the seed not run, for checking sign-up, onboarding or billing itself. It " <>
                "only applies to a name's first call: a reconnect keeps whoever the browser already is, so " <>
                "ask for a bare one under a new name."
          }
        }
      }
    },
    %{
      "name" => "browser_problems",
      "description" =>
        "Everything the browser complained about since this was last asked: uncaught exceptions, " <>
          "console errors, failed requests, a crashed page. Draining, so what comes back belongs " <>
          "to whatever just ran. Ask often.",
      "inputSchema" => %{"type" => "object", "properties" => %{"browser" => @browser}}
    },
    %{
      "name" => "browser_close",
      "description" =>
        "Close your browser once you are done with it: its tab, its context and its sign-in go, and " <>
          "its place is free for another of the task's browsers. Call it last, after everything you " <>
          "need from the page is saved. browser_connect with the same name opens a new one, signed " <>
          "in as a new account.",
      "inputSchema" => %{"type" => "object", "properties" => %{"browser" => @browser}}
    }
  ]

  @device_tools [
    %{
      "name" => "device_connect",
      "description" =>
        "For QA and the demo on iOS or Android, the device version of browser_connect. Boots your sandbox's own " <>
          "iOS simulator or Android emulator, installs and opens the app you built, and signs it in with the " <>
          "project's account seed's test sign-in link. Drive it with Maestro (`maestro test <flow>.yaml`); " <>
          "`qa_shot`, `save_screen` and the demo tools take their pictures and video from it.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "app" => %{
            "type" => "string",
            "description" =>
              "The absolute path of the app you built: an `.app` bundle for the simulator or an `.apk` for the " <>
                "emulator. Left out, the device boots with nothing installed."
          }
        }
      }
    }
  ]

  @mac_tools [
    %{
      "name" => "mac_connect",
      "description" =>
        "Borrow a Mac for iOS or Android: its iOS Simulator, Android emulator, Xcode and Android SDK, as your task's " <>
          "own macOS user. Puts an SSH key and config in your sandbox, so `ssh -F /tmp/rail-mac/config mac '<command>'` " <>
          "runs a command there, `rsync -e 'ssh -F /tmp/rail-mac/config'` copies your checkout over, and `ssh -R` lets " <>
          "the simulator reach your app's server. A Mac serves one task at a time, so this waits while another holds " <>
          "it. It is yours until your turn ends or you call mac_release.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "platform" => %{
            "type" => "string",
            "enum" => ["ios", "android"],
            "description" => "Which simulator you need. Left out, the platform you check."
          }
        }
      }
    },
    %{
      "name" => "mac_release",
      "description" =>
        "Give the Mac back as soon as you are done with it, so another task can use it. Your files there stay for " <>
          "your next mac_connect.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    }
  ]

  @platform_tools [
    %{
      "name" => "run_platform_check",
      "description" =>
        "Run a build or test command for a platform this change spans, against your checkout as it is now. For " <>
          "iOS or Android it runs on a Mac Rail lends the task for it, with that platform's environment, after " <>
          "your checkout is copied there; for web, in your own pod. Waits for it, and for a free Mac first, and " <>
          "returns the end of its output and its exit status. Use it for what your pod cannot build, such as " <>
          "`xcodebuild`.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "platform" => %{"type" => "string", "enum" => ["web", "ios", "android"]},
          "command" => %{"type" => "string", "description" => "A shell command, run from the checkout's root."}
        },
        "required" => ["platform", "command"]
      }
    }
  ]

  @qa_tools [
    %{
      "name" => "qa_plan",
      "description" =>
        "Write the checklist for this pass, before anything is opened. Each check is one thing to " <>
          "verify in the running application, named while the answer is still unknown. Start from " <>
          "the ticket's acceptance criteria - every one of them gets at least one check quoting " <>
          "it in `criterion` - and add whatever else this change makes worth looking at. Rail " <>
          "shows the list to the human watching and marks each row off as you report it, so this " <>
          "is also how a pass says what it is going to do. Calling it again replaces the whole list, " <>
          "except that a row an earlier pass already answered keeps that answer when you list it again " <>
          "under the same key - so a second pass lists everything and drives only what has changed.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "checks" => %{
            "type" => "array",
            "description" => "Every check this pass will run, in the order you will run them.",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "key" => %{"type" => "string", "description" => "Lowercase hyphenated name, unique in this list."},
                "title" => %{"type" => "string", "description" => "What this check verifies, in one line."},
                "group" => %{
                  "type" => "string",
                  "description" =>
                    ~s(The heading this row sits under, a few words - "Setup", "Acceptance checks", ) <>
                      "\"Around the change\". Rows sharing one are shown together, in the order first seen."
                },
                "criterion" => %{
                  "type" => "string",
                  "description" =>
                    "The acceptance criterion this check verifies, quoted from the ticket. Every " <>
                      "criterion needs at least one check against it, and the panel reads the " <>
                      "checklist as the answer to whether they were all covered."
                }
              },
              "required" => ["key", "title"]
            }
          }
        },
        "required" => ["checks"]
      }
    },
    %{
      "name" => "qa_check",
      "description" =>
        "Mark one checklist row as run, as soon as you have run it rather than at the end. " <>
          "`outcome` is `pass`, `fail` or `skipped`. A row you will raise a finding against is a " <>
          "`fail`, and the only exception is a defect that was already there before this change - " <>
          "the checklist and the findings are one account of the same pass, and a list of passes " <>
          "over a report of findings is a pass nobody can believe. A defect belonging to no row " <>
          "you planned means calling `qa_plan` again with the row added, then marking it.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "key" => %{"type" => "string", "description" => "The key of the check, from qa_plan."},
          "outcome" => %{"type" => "string", "enum" => ["pass", "fail", "skipped"]},
          "note" => %{"type" => "string", "description" => "One line on what you saw, or why it was skipped."}
        },
        "required" => ["key", "outcome"]
      }
    },
    %{
      "name" => "qa_shot",
      "description" =>
        "Photograph the page and save it in the QA folder. Say what the picture is of; Rail names the file " <>
          "and returns its path with the picture attached, so you check it in the same turn. The path goes in " <>
          "your report for a finding's evidence: the path, never the picture. Take it at the point a check asserts something on screen, not after every keystroke. A " <>
          "picture all one color is refused and nothing is saved.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string", "description" => "What this picture shows."},
          "browser" => @browser,
          "width" => @width
        },
        "required" => ["name"]
      }
    },
    %{
      "name" => "save_screen",
      "description" =>
        "Photograph one screen state the change affects and save it as that state's image for HEAD's commit and " <>
          "this round. It replaces the state's earlier picture. Take it of the state as the change leaves it, under the " <>
          "same `key` every round. Refused while the checkout has uncommitted changes, and for a picture all one color, " <>
          "which keeps the earlier one. Returns the path, which a finding can cite as evidence, with the picture attached.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "key" => %{
            "type" => "string",
            "description" => "The state's name, lowercase letters, digits and dashes, the same every round."
          },
          "label" => %{
            "type" => "string",
            "description" => "What the state shows, as the human reads it, such as `File list just after Send`."
          },
          "browser" => @browser,
          "width" => @width
        },
        "required" => ["key", "label"]
      }
    },
    %{
      "name" => "carry_screen",
      "description" =>
        "Carry a screen state an earlier round shot into this round as it is, for a state this round's change " <>
          "has not touched. Only this round's states are shown once it has any, so one you neither shoot nor " <>
          "carry drops off. The picture keeps the commit it was taken on.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "key" => %{"type" => "string", "description" => "The state's key, as an earlier round saved it."}
        },
        "required" => ["key"]
      }
    }
  ]

  @demo_tools [
    %{
      "name" => "demo_start",
      "description" =>
        "Start recording, and throw away anything filmed before now. Nothing is recorded until you " <>
          "call this, so signing in, reading the application and working out how the flow goes are " <>
          "all off camera - which is the point. Drive the whole walkthrough once to find out how it " <>
          "behaves, put any data you changed back, and then call this and do the run you now know. " <>
          "Calling it again starts another take and discards the last one, so a walkthrough that " <>
          "went wrong costs a retake rather than a bad video. It films the browser named `browser`.",
      "inputSchema" => %{"type" => "object", "properties" => %{"browser" => @browser}}
    },
    %{
      "name" => "demo_say",
      "description" =>
        "Narrate the next beat of the walkthrough. Say it immediately before you do the thing, " <>
          "not after: Rail stamps it against the recording's clock and the caption goes up while " <>
          "the action happens. One sentence, spoken to the person watching as a presenter would say it, " <>
          "in the words someone who has never seen this codebase " <>
          "would use - what is about to happen and why it matters, never the mechanics of how you " <>
          "are clicking it. Name the acceptance criterion in `criterion` when the beat is what " <>
          "proves one; that is what says the walkthrough covered the ticket rather than wandered " <>
          "around the application. Rail speaks the caption aloud as the voice-over, word for word, so " <>
          "write it in words: letters, numbers and sentence punctuation, with no hyphens, slashes or " <>
          "other symbols. A caption with any is refused.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "text" => %{"type" => "string", "description" => "The caption, one sentence in words only."},
          "criterion" => %{
            "type" => "string",
            "description" => "The acceptance criterion this beat proves, quoted from the ticket."
          }
        },
        "required" => ["text"]
      }
    },
    %{
      "name" => "demo_cut",
      "description" =>
        "Mark where you start setting up for the next beat. Call it before you seed data, switch user, reload " <>
          "or wait between beats: the video leaves out what the page does from here to your next caption. Never " <>
          "call it between a caption and the action it describes.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    }
  ]

  @range %{
    "file" => %{"type" => "string", "description" => "Relative to the checkout's root."},
    "line" => %{"type" => "integer", "description" => "The first line, a positive whole number."},
    "end_line" => %{"type" => "integer", "description" => "The last line, when it spans more than one."}
  }

  @design_tools [
    %{
      "name" => "save_design_option",
      "description" =>
        "Save one design option once its page `<key>.html` exists in the design folder, and save it again " <>
          "whenever it changes. The panel shows each option as it is saved, while " <>
          "the others are still being built. Three options come first, and more can follow under new keys before " <>
          "the human picks. Only the picked one can be saved after.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "key" => %{
            "type" => "string",
            "description" => "Lowercase letters, digits and dashes. It names the option's files."
          },
          "title" => %{"type" => "string", "description" => "The option's name."},
          "summary" => %{"type" => "string", "description" => "One or two sentences: the position this option takes."},
          "good_at" => %{"type" => "array", "items" => %{"type" => "string"}, "description" => "Short phrases."},
          "costs" => %{"type" => "array", "items" => %{"type" => "string"}, "description" => "Short phrases."},
          "assumptions" => %{
            "type" => "string",
            "description" => "What you assumed, so it can be vetoed; empty when nothing."
          }
        },
        "required" => ["key", "title", "summary"]
      }
    }
  ]

  @plan_tools [
    %{
      "name" => "save_plan",
      "description" =>
        "Save the plan: the ticket and the implementation plan, with the design option the plan is written for. " <>
          "The panel shows each save at once, so save the ticket as soon as you have a draft, before the " <>
          "implementation plan exists, and save again after every change. A part you leave out stays as the last " <>
          "save left it, and a part you give replaces it in full. `plan` must open with the `## Implementation " <>
          "plan` heading and hold the `###` sections your brief lists, in order. A save in the wrong shape is " <>
          "refused naming what to fix, and the last good save stays. Approval needs the plan saved for the option " <>
          "the human picked.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "title" => %{"type" => "string", "description" => "The ticket title, one line."},
          "description" => %{"type" => "string", "description" => "The ticket body, in markdown, verbatim."},
          "priority" => %{
            "type" => "string",
            "enum" => ["urgent", "high", "medium", "low"],
            "description" => "Never saved, the issue's own priority stays."
          },
          "estimate" => %{
            "type" => "integer",
            "description" => "Points, zero or more. Never saved, the issue's own estimate stays."
          },
          "plan" => %{"type" => "string", "description" => "The whole implementation plan, in markdown."},
          "record_demo" => %{
            "type" => "boolean",
            "description" => "True when the change has something on screen worth a recorded walkthrough once it is built."
          },
          "design" => %{
            "type" => "string",
            "description" =>
              "The key of the saved design option the implementation plan is written for. Leave it out when " <>
                "there are no options, or while the plan leaves the screen open before the pick."
          }
        }
      }
    }
  ]

  @review_lead_tools [
    %{
      "name" => "save_finding",
      "description" =>
        "Save one finding once the round has confirmed it; the human rules on each in Rail. A new key needs " <>
          "everything the finding says, its evidence and every place its rule applies, and a save missing a " <>
          "field, over a limit or holding tool-call markup is refused naming the field: fix it and save again. " <>
          "Saving a known key on a later round takes only its `status`, a `note` and any new `evidence`; what " <>
          "it said when raised never changes.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "key" => %{
            "type" => "string",
            "description" =>
              "Your own name for the problem, lowercase with hyphens, the same for the same problem across rounds."
          },
          "kind" => %{"type" => "string", "enum" => ["code", "screen"], "description" => "In the diff, or on screen."},
          "raised_by" => %{
            "type" => "string",
            "enum" => ["code_reviewer", "explorer", "review_lead", "coderabbit"],
            "description" => "Who found it."
          },
          "title" => %{
            "type" => "string",
            "description" => "The one thing that goes wrong, as the person it happens to would notice it, 90 characters."
          },
          "issue_title" => %{
            "type" => "string",
            "description" =>
              "The title of the ticket a New issue ruling files: the change to make, as the app behaves once it is " <>
                "made, 90 characters. Required with recommendation `new_issue`; write it on every finding."
          },
          "problem" => %{
            "type" => "string",
            "description" =>
              "What goes wrong first, then its cause: who does what and where, what happens and what should " <>
                "happen instead, then the code that makes it happen. Short sentences in everyday words a teammate " <>
                "who has not read the diff follows on one read. At most four sentences, 500 characters."
          },
          "file" => @range["file"],
          "line" => @range["line"],
          "end_line" => @range["end_line"],
          "screen" => %{"type" => "string", "description" => "For a screen finding, where it was seen."},
          "steps" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "For a screen finding, the steps that reach it, one each."
          },
          "check" => %{"type" => "string", "description" => "The key of the checklist row it came out of, if any."},
          "fix" => %{
            "type" => "string",
            "description" => "At most two sentences, 300 characters, pointing the way rather than writing the patch."
          },
          "why" => %{"type" => "string", "description" => "Why fix it or leave it, 200 characters."},
          "rule" => %{"type" => "string", "description" => "The rule the change breaks, 160 characters."},
          "places" => %{
            "type" => "array",
            "description" => "Every place the rule applies: a code range with a short label, or a screen with its steps.",
            "items" => %{
              "type" => "object",
              "properties" =>
                Map.merge(@range, %{
                  "label" => %{"type" => "string", "description" => "A few words naming it, 80 characters."},
                  "screen" => %{"type" => "string"},
                  "steps" => %{"type" => "array", "items" => %{"type" => "string"}}
                })
            }
          },
          "evidence" => %{
            "type" => "array",
            "description" =>
              "At least one piece: a `code` range in the checkout, a file in the QA folder as `path`, such as " <>
                "a picture qa_shot saved or a log a pass wrote, which Rail attaches to the finding, or a small " <>
                "value as `text`.",
            "items" => %{
              "type" => "object",
              "properties" =>
                Map.merge(@range, %{
                  "name" => %{"type" => "string", "description" => "What it shows."},
                  "kind" => %{"type" => "string", "enum" => ["code", "screenshot", "log", "query", "note"]},
                  "path" => %{"type" => "string", "description" => "Relative to the QA folder."},
                  "browser" => %{"type" => "string", "description" => "The browser it was taken in, if any."},
                  "text" => %{"type" => "string", "description" => "Something small enough to read inline."}
                }),
              "required" => ["name", "kind"]
            }
          },
          "severity" => %{
            "type" => "string",
            "enum" => ["blocker", "major", "minor", "nit"],
            "description" => "How much it matters."
          },
          "recommendation" => %{
            "type" => "string",
            "enum" => ["fix", "skip", "new_issue"],
            "description" =>
              "Whether you would fix it, skip it or file it as a new issue. Your advice; the human decides. Search " <>
                "the project's tickets with `search_issues` before `new_issue`: when one already covers the change, " <>
                "recommend `skip` and name that ticket in `why`."
          },
          "checklist_rule" => %{
            "type" => "string",
            "description" =>
              "The id of the checklist rule it comes from; leave it out when it comes from none. A finding a " <>
                "calibration rule says not to raise is still saved, with that rule's id."
          },
          "status" => %{
            "type" => "string",
            "enum" => ["open", "fixed", "not_fixed"],
            "description" =>
              "On a later round, whether a finding raised before is now fixed. A finding ruled Fix saved fixed " <>
                "in a fix round is its fix report, and needs `covered`, `left` where a place is left, `test` " <>
                "and `files`."
          },
          "note" => %{"type" => "string", "description" => "What this round checked and saw, 300 characters."},
          "covered" => %{
            "type" => "array",
            "items" => %{"type" => "integer"},
            "description" => "In a fix report: the numbers of the places, from 1, the fix covers."
          },
          "left" => %{
            "type" => "array",
            "description" => "In a fix report: the places the fix leaves as they are, and why.",
            "items" => %{
              "type" => "object",
              "properties" => %{"place" => %{"type" => "integer"}, "reason" => %{"type" => "string"}},
              "required" => ["place", "reason"]
            }
          },
          "test" => %{
            "type" => "object",
            "description" => "In a fix report: the test that failed before the fix.",
            "properties" => %{"file" => %{"type" => "string"}, "name" => %{"type" => "string"}},
            "required" => ["file", "name"]
          },
          "files" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" =>
              "In a fix report: the files the fix changed, a screen finding's especially, since a screen place names none."
          }
        },
        "required" => ["key"]
      }
    },
    %{
      "name" => "save_fix_plan",
      "description" =>
        "Save the plan for the next round, once the review is saved; each save replaces the last, and the human " <>
          "approves it in Rail, which starts an engineer on it. Markdown: a short summary, then `### What changes` " <>
          "with a `#### `key`` for each finding to fix, by its key in backticks, and a `#### Comment N` for each " <>
          "comment the human sent, by its " <>
          "number, each saying what will change or why nothing will. Then `### File-level changes`, a card per file " <>
          "as the first plan's `### Changes` has: a `#### `path`` heading, followed by `deleted` when the file goes; " <>
          "a sentence or two on what changes in it, naming the item it is for by the finding's key in backticks or " <>
          "`comment N`; then, when it adds or changes public functions, one fenced block of their signatures; then, " <>
          "always, one fenced block marked `sketch`, such as ```elixir sketch, showing every change the file gets: " <>
          "each new or changed function, private ones included, with `# ...` for code left as it is, and a " <>
          "document's new wording word for word. Only a deleted file or an image goes without a sketch. " <>
          "Then `### Verification`. Leave out the last two when " <>
          "nothing will change, but save no plan in which nothing changes: name the findings to rule Skip instead. " <>
          "A `### Changes to the plan` section comes first when the human asked to change the " <>
          "ticket, its criteria or the first plan. A plan that leaves out a finding to fix or a comment is refused " <>
          "with what to fix.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "plan" => %{"type" => "string", "description" => "The whole plan, in markdown."},
          "record_demo" => %{
            "type" => "boolean",
            "description" => "True when a new demo should be recorded once this round is built."
          },
          "title" => %{
            "type" => "string",
            "description" => "Only when a person asked to change the ticket: its whole new title."
          },
          "description" => %{
            "type" => "string",
            "description" =>
              "Only when a person asked to change the ticket or its acceptance criteria: its whole new description, " <>
                "criteria included. The ticket is updated when the plan is approved."
          },
          "design_changed" => %{
            "type" => "boolean",
            "description" =>
              "True when, as a person asked, you saved the picked design again with `save_design_option`. Its " <>
                "picture on the ticket is replaced when the plan is approved."
          }
        },
        "required" => ["plan"]
      }
    },
    %{
      "name" => "save_review",
      "description" =>
        "Say the round is finished, once every finding is saved and every check settled. Call it last, and " <>
          "call it when the round found nothing too. A round that ends without it has not reported.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    }
  ]

  @demo_report_tools [
    %{
      "name" => "save_demo",
      "description" =>
        "Save the write-up of the recording straight after the last beat: it stops the recording and Rail " <>
          "encodes it and publishes the video. Saving again after another take replaces it.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "title" => %{"type" => "string", "description" => "What this change lets somebody do, in a few words."},
          "summary" => %{
            "type" => "string",
            "description" => "Two or three sentences: what the change is, and what the walkthrough shows."
          },
          "not_shown" => %{
            "type" => "string",
            "description" => "Anything on the ticket the recording does not cover, and why; empty when nothing."
          }
        },
        "required" => ["title", "summary"]
      }
    }
  ]

  @report_tools [
    %{
      "name" => "save_report",
      "description" =>
        "Save your report for this round: what you changed, saw or read, as your brief asks. Nobody relays for " <>
          "you, so this is how the agents after you hear it. Each save replaces the last, so save the whole of " <>
          "it, before you end your turn.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"report" => %{"type" => "string", "description" => "The whole report, in markdown."}},
        "required" => ["report"]
      }
    }
  ]

  @stage_output_tools [
    %{
      "name" => "save_stage_output",
      "description" =>
        "Save this stage's output: one markdown file, the whole of it. The person reviewing the stage reads it, and " <>
          "every later stage is given it. Each save replaces the last, so save the whole file every time.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"markdown" => %{"type" => "string", "description" => "The whole file, in markdown."}},
        "required" => ["markdown"]
      }
    }
  ]

  @learnings_tools [
    %{
      "name" => "save_learning_proposal",
      "description" =>
        "Propose a change to the project's rules from this task: `add` a new rule, `rewrite` the rule in `target` " <>
          "with new wording, `retire` the rule in `target`, or `promote` the rule in `target` to `promote_to`, " <>
          "where it is enforced or always read. A person approves or rejects it " <>
          "beside your conversation. Pass `proposal` with the id an earlier save returned to change that proposal " <>
          "instead, giving only what changes; one a person already decided can no longer change.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "action" => %{"type" => "string", "enum" => ["add", "rewrite", "retire", "promote"]},
          "proposal" => %{"type" => "string", "description" => "The id of your proposal to change, `lpr_...`."},
          "target" => %{
            "type" => "string",
            "description" => "For rewrite, retire and promote, the rule's id from rules.md."
          },
          "promote_to" => %{
            "type" => "string",
            "enum" => Enum.map(LearningProposal.promote_targets(), &Atom.to_string/1),
            "description" =>
              "For promote: `credo_check` (a lint check the project runs), `role_prompt` (the prompt of the " <>
                "roles it is for) or `claude_md` (a line in the repository's CLAUDE.md). Approving opens an issue to do it. " <>
                "A rule rules.md says is already being promoted is refused."
          },
          "evidence" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" =>
              "For add, the `obs_...` ids from observations.md the rule comes from. They become its sources once approved."
          },
          "title" => %{
            "type" => "string",
            "description" =>
              "One line saying what this changes. For promote it is the title of the issue approving opens: the " <>
                "change, such as \"A Credo check refuses Repo calls in a LiveView\"."
          },
          "summary" => %{"type" => "string", "description" => "A few words on why, from this task."},
          "rule" => %{"type" => "string", "description" => "For add and rewrite, the rule as one instruction."},
          "why" => %{"type" => "string", "description" => "What breaks without it."},
          "kind" => %{"type" => "string", "enum" => Enum.map(Learning.kinds(), &Atom.to_string/1)},
          "roles" => %{
            "type" => "array",
            "items" => %{"type" => "string", "enum" => Enum.map(Learning.roles(), &Atom.to_string/1)},
            "description" => "The roles it applies to; leave it out for every role."
          },
          "path_glob" => %{
            "type" => "string",
            "description" => "Scopes the rule to files, such as `lib/rail_web/**`."
          }
        }
      }
    }
  ]

  @question_tools [
    %{
      "name" => "ask_questions",
      "description" =>
        "Ask the human what you could not settle yourself, the whole round in one call, before you end your turn. " <>
          "The human sees the round when your turn ends and the answers come back as one message. A second call in " <>
          "the same turn adds to the same round, and a question already asked is not asked twice.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "questions" => %{
            "type" => "array",
            "description" => "Every question you could not close, in the order the human should answer them.",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "prompt" => %{"type" => "string", "description" => "The question, in a sentence or two."},
                "options" => %{
                  "type" => "array",
                  "items" => %{"type" => "string"},
                  "description" =>
                    "The answers to pick from, your recommended one first. Leave it out when the answer is free text."
                }
              },
              "required" => ["prompt"]
            }
          }
        },
        "required" => ["questions"]
      }
    }
  ]

  @knowledge_tools [
    %{
      "name" => "knowledge_search",
      "description" =>
        "Search the rules this project has learned from people's corrections and decisions, nearest " <>
          "first. Search before you ask a question, before you depart from the plan, and before you " <>
          "change a module you do not know: the answer is often already a rule. Describe what you are " <>
          "about to do or decide in a sentence; the search matches meaning, not words.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "query" => %{"type" => "string", "description" => "What you are about to decide, ask or change."}
        },
        "required" => ["query"]
      }
    }
  ]

  @issue_tools [
    %{
      "name" => "search_issues",
      "description" =>
        "Search this project's tickets by meaning, nearest first, finished and archived ones included. Each comes " <>
          "back with its identifier, title and status. Search before you draft or cite a ticket, and try more than " <>
          "one phrasing: the reporter's words, then the names you found in the code.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "query" => %{"type" => "string", "description" => "The problem or request, described in a sentence."}
        },
        "required" => ["query"]
      }
    },
    %{
      "name" => "get_issue",
      "description" =>
        "Open one of this project's tickets by its identifier, such as one `search_issues` listed, and read its " <>
          "title, status, priority, estimate, URL, description and comments.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "identifier" => %{"type" => "string", "description" => "The ticket's identifier, such as `RAIL-12`."}
        },
        "required" => ["identifier"]
      }
    }
  ]

  @support_tools [
    %{
      "name" => "support_read",
      "description" =>
        "Read the support conversation this issue was created from, as it stands now: every message between the " <>
          "customer and the support team, oldest first, with who wrote it, as what and when, internal notes included. " <>
          "Says so when the issue did not come from support.",
      "inputSchema" => %{"type" => "object", "properties" => %{}}
    }
  ]

  @doc """
  The tools Rail serves this run itself: the save tools each agent hands its output over with, the browser for
  the four that drive the app, `ask_questions` for the agents a person talks to, and the knowledge base and the
  project's tickets for all. A custom stage's role saves its file with `save_stage_output`, and the curator on a
  task its proposals with `save_learning_proposal`.
  """
  def mcp_tools(%Role{stage: :plan}),
    do:
      @browser_tools ++
        @design_tools ++ @plan_tools ++ @support_tools ++ @question_tools ++ @knowledge_tools ++ @issue_tools

  def mcp_tools(%Role{stage: :engineer}),
    do:
      @browser_tools ++
        @mac_tools ++ @platform_tools ++ @report_tools ++ @question_tools ++ @knowledge_tools ++ @issue_tools

  def mcp_tools(%Role{stage: :qa}),
    do: @browser_tools ++ @device_tools ++ @mac_tools ++ @qa_tools ++ @report_tools ++ @knowledge_tools ++ @issue_tools

  def mcp_tools(%Role{stage: :review}), do: @report_tools ++ @knowledge_tools ++ @issue_tools

  def mcp_tools(%Role{stage: :demo}),
    do:
      @browser_tools ++
        @device_tools ++ @mac_tools ++ @demo_tools ++ @demo_report_tools ++ @knowledge_tools ++ @issue_tools

  def mcp_tools(%Role{stage: :review_lead}),
    do: @review_lead_tools ++ @design_tools ++ @question_tools ++ @knowledge_tools ++ @issue_tools

  def mcp_tools(%Role{stage: :curator}), do: @learnings_tools ++ @knowledge_tools ++ @issue_tools

  def mcp_tools(%Role{custom_stage: name}) when is_binary(name),
    do: @stage_output_tools ++ @question_tools ++ @knowledge_tools ++ @issue_tools

  def mcp_tools(%Role{}), do: @knowledge_tools ++ @issue_tools
end
