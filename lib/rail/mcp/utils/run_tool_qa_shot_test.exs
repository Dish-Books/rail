defmodule Rail.Mcp.Utils.RunToolQaShotTest do
  use Rail.DataCase, async: true

  import Rail.Mcp.Utils.RunToolQaShot

  alias Rail.Pipeline.Schemas.QaShot
  alias Rail.Storage.Clients.ObjectStorage
  alias Rail.Tools
  alias Rail.Tools.BrowserSession
  alias Rail.Tools.Schemas.OsProcess

  setup %{project: project} do
    flat = File.read!("test/support/fixtures/flat_page.png")
    empty_list = File.read!("test/support/fixtures/empty_list_page.png")
    viewport = %{"pageX" => 0, "pageY" => 0, "clientWidth" => 1920, "clientHeight" => 1080, "scale" => 1}

    stub(BrowserSession, :call, fn
      _session, "Page.getLayoutMetrics", _params -> {:ok, %{"cssVisualViewport" => viewport}}
      _session, "Page.captureScreenshot", %{format: "png"} -> {:ok, %{"data" => Base.encode64(empty_list)}}
      _session, _method, _params -> {:ok, %{"data" => Base.encode64("jpeg bytes")}}
    end)

    %{task: learnings_task(project, "QSH-1", :review), flat: flat, viewport: viewport}
  end

  test "photographs the browser it names and says where it was saved, with the picture", %{task: task} do
    expect(Tools, :start_browser_session, fn ^task, "explorer-1", [{:existing, true} | _opts] -> {:ok, self()} end)
    prefix = "/rail_bucket/tasks/#{task.id}/qa/shots/the-saved-bill-"

    Req.Test.expect(ObjectStorage, fn %{method: "PUT"} = conn ->
      assert String.starts_with?(conn.request_path, prefix)
      assert {:ok, "jpeg bytes", conn} = Plug.Conn.read_body(conn)
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert {:ok, "Saved as shots/the-saved-bill-" <> said, "jpeg bytes"} =
             run_tool_qa_shot(task, %{"name" => "The saved bill", "browser" => "explorer-1"}, stage: :qa)

    assert said =~ "the picture is attached"
    assert said =~ "Cite the path in your report"
    refute said =~ "back at its own width"
    assert [%QaShot{file: "shots/the-saved-bill-" <> _name}] = Repo.all(QaShot)
  end

  test "a shot the bucket will not keep is an error, and no shot", %{task: task} do
    stub(Tools, :start_browser_session, fn _task, _name, _opts -> {:ok, self()} end)
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 503, "down"))

    assert {:error, {:storage_error, 503, "down"}} =
             run_tool_qa_shot(task, %{"name" => "The saved bill", "browser" => "explorer-1"}, stage: :qa)

    assert [] = Repo.all(QaShot)
  end

  test "a shot that names no browser photographs QA's own", %{task: task} do
    expect(Tools, :start_browser_session, fn ^task, "qa", [{:existing, false} | _opts] -> {:ok, self()} end)
    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    assert {:ok, "Saved as shots/signed-in-" <> _said, _picture} =
             run_tool_qa_shot(task, %{"name" => "Signed in"}, stage: :qa)
  end

  test "a browser browser_connect never opened is refused and nothing is saved", %{task: task} do
    stub(Tools, :start_browser_session, fn _task, _name, _opts -> {:error, :no_browser} end)

    assert {:refused, "No browser named `typo` on this task." <> _rest} =
             run_tool_qa_shot(task, %{"name" => "Signed in", "browser" => "typo"}, stage: :qa)

    assert [] = Repo.all(QaShot)
  end

  test "a shot without a name, or with one that is not text, is refused before any browser", %{task: task} do
    reject(Tools, :start_browser_session, 3)

    assert {:refused, "qa_shot needs a `name`" <> _rest} = run_tool_qa_shot(task, %{}, stage: :qa)
    assert {:refused, "qa_shot needs a `name`" <> _rest} = run_tool_qa_shot(task, %{"name" => 42}, stage: :qa)
  end

  test "a page the browser cannot photograph is an error, not a picture", %{task: task, viewport: viewport} do
    stub(Tools, :start_browser_session, fn _task, _name, _opts -> {:ok, self()} end)

    stub(BrowserSession, :call, fn
      _session, "Page.getLayoutMetrics", _params -> {:ok, %{"cssVisualViewport" => viewport}}
      _session, _method, _params -> {:ok, %{"data" => Base.encode64("not a picture")}}
    end)

    assert {:error, :unreadable_screenshot} =
             run_tool_qa_shot(task, %{"name" => "Blank", "browser" => "explorer-1"}, stage: :qa)
  end

  test "a picture all one color is refused and nothing is saved", %{task: task, flat: flat, viewport: viewport} do
    stub(Tools, :start_browser_session, fn _task, _name, _opts -> {:ok, self()} end)

    stub(BrowserSession, :call, fn
      _session, "Page.getLayoutMetrics", _params -> {:ok, %{"cssVisualViewport" => viewport}}
      _session, _method, _params -> {:ok, %{"data" => Base.encode64(flat)}}
    end)

    assert {:refused, "Refused, nothing saved. The picture came back all one color" <> said} =
             run_tool_qa_shot(task, %{"name" => "The saved bill", "browser" => "explorer-1"}, stage: :qa)

    assert said =~ "report that with its URL and the steps that reach it, as text"
    assert [] = Repo.all(QaShot)
  end

  test "a width is the width the page is laid out at for the picture", %{task: task} do
    stub(Tools, :start_browser_session, fn _task, _name, _opts -> {:ok, self()} end)

    expect(Tools, :capture_browser_evidence, fn _session, "Bill list at 768", [width: 768] ->
      {:ok, "shots/bill-list-at-768-1.jpg", "jpeg bytes", "preview"}
    end)

    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    assert {:ok, "Saved as shots/bill-list-at-768-1.jpg, and the picture is attached." <> said, "preview"} =
             run_tool_qa_shot(task, %{"name" => "Bill list at 768", "browser" => "explorer-1", "width" => 768},
               stage: :qa
             )

    assert said =~ "The tab is back at its own width now, so a script holding a resize has to set it again."
  end

  test "a width of nil is the tab's own width", %{task: task} do
    stub(Tools, :start_browser_session, fn _task, _name, _opts -> {:ok, self()} end)

    expect(Tools, :capture_browser_evidence, fn _session, "Bill list", [width: nil] ->
      {:ok, "shots/bill-list-1.jpg", "jpeg bytes", "preview"}
    end)

    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    assert {:ok, "Saved as shots/bill-list-1.jpg, and the picture is attached." <> _rest, "preview"} =
             run_tool_qa_shot(task, %{"name" => "Bill list", "browser" => "explorer-1", "width" => nil}, stage: :qa)
  end

  test "a width outside 320 to 1920, or not a whole number, is refused before any browser", %{task: task} do
    reject(Tools, :start_browser_session, 3)

    for width <- [319, 1921, 1024.0, "1024"] do
      assert {:refused, "`width` is the width to lay the page out at" <> _rest} =
               run_tool_qa_shot(task, %{"name" => "Narrow", "browser" => "explorer-1", "width" => width}, stage: :qa)
    end
  end

  test "on Android the shot is the emulator's screen", %{task: task} do
    android = %OsProcess{platform: :android}
    reject(Tools, :start_browser_session, 3)

    expect(Tools, :capture_device_evidence, fn ^android, "Bill list" ->
      {:ok, "android/shots/bill-list-1.jpg", "jpeg", "jpeg"}
    end)

    Req.Test.expect(ObjectStorage, &Plug.Conn.send_resp(&1, 200, ""))

    assert {:ok, "Saved as android/shots/bill-list-1.jpg" <> said, "jpeg"} =
             run_tool_qa_shot(task, %{"name" => "Bill list"}, stage: :qa, os_process: android)

    refute said =~ "back at its own width"

    expect(Tools, :capture_device_evidence, fn ^android, "Bill list" -> {:error, {:failed, "no device"}} end)

    assert {:refused, said} = run_tool_qa_shot(task, %{"name" => "Bill list"}, stage: :qa, os_process: android)
    assert said =~ "Call device_connect first"
  end
end
