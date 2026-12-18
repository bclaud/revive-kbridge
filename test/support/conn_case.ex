defmodule ReviveKbridgeWeb.ConnCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint ReviveKbridgeWeb.Endpoint

      use ReviveKbridgeWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import ReviveKbridgeWeb.ConnCase
    end
  end

  setup tags do
    ReviveKbridge.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
