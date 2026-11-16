defmodule Macaw.Live.Test.ErrorHTML do
  @moduledoc false
  # The endpoint's error page: its status alone, so a raise in a test request is re-raised
  # to the test as itself rather than as a missing template.
  def render(template, _assigns), do: template
end
