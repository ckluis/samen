defmodule Samen.Web.Gettext do
  @moduledoc """
  The texts of the framework's pages. `use Gettext, backend: Samen.Web.Gettext`, then `{gettext("Save")}` in a template and
  `title={gettext("Archive this contact")}` in an attribute. An app replaces a text as `Samen.Languages.Backend` describes; its own
  pages use its own backend.
  """
  use Samen.Languages.Backend, otp_app: :samen_web, app_words: true
end
