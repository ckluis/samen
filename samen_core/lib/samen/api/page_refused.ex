defmodule Samen.Api.PageRefused do
  @moduledoc """
  The answer to a page whose pagination cursors cannot be shown to hold only values stored in clear
  (`Samen.Api.CursorGuard`). It names no field and no value, and it makes no claim about the request's `sort` parameter:
  a page read with no caller sort has cursors too.

  On the JSON:API it is a 400 `page_refused` (`Samen.Api.QueryErrors`); to host code it is the error of an
  `Ash.Error.Invalid` returned by the read.
  """
  use Splode.Error, fields: [:resource], class: :invalid

  def message(_error), do: "This page cannot be served: its pagination cursors may hold only values stored in clear."
end
