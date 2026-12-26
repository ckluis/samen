defmodule Samen.Gettext do
  @moduledoc """
  The texts of samen_core that a person reads: mails, notices, refusals. `use Gettext, backend: Samen.Gettext`, then `gettext("…")`.
  An app replaces a text as `Samen.Languages.Backend` describes.
  """
  use Samen.Languages.Backend, otp_app: :samen_core, app_words: true
end
