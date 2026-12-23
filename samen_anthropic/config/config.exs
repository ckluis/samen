import Config

# This package has no database. `samen_core` compiles here as a dependency and its own resources name a repo while they compile
# (`Samen.Repo`), so this build names the framework's test repo. Nothing starts it or queries it. An app that uses this package
# reads its own config, never this file.
config :samen_core, :repo, SamenCore.TestRepo
