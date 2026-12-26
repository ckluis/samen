defmodule SamenCore.Test.OwnWords do
  @moduledoc "A backend of the framework with a Dutch translation, for `Samen.LanguagesTest`."
  use Samen.Languages.Backend, otp_app: :samen_core, priv: "test/support/words_own", app_words: true
end

defmodule SamenCore.Test.AppWords do
  @moduledoc "The words of an app for the framework's texts: Dutch, and one English word."
  use Gettext.Backend, otp_app: :samen_core, priv: "test/support/words_app"
end

defmodule SamenCore.Test.AppOwnPages do
  @moduledoc "The backend of an app for its own pages: the same Dutch file, and no words of an app in front."
  use Samen.Languages.Backend, otp_app: :samen_core, priv: "test/support/words_pages"
end

defmodule SamenCore.Test.Texts do
  @moduledoc "Code that says something, with the macros of Gettext on `SamenCore.Test.OwnWords`."
  use Gettext, backend: SamenCore.Test.OwnWords


  def contacts, do: gettext("Contacts")
  def renews(date), do: gettext("Renews on %{date}.", date: date)
  def calls(n), do: ngettext("1 call", "%{count} calls", n)
  def untranslated, do: gettext("Nobody translated this")
end
