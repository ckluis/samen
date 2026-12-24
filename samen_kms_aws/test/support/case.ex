defmodule SamenKmsAws.Case do
  @moduledoc "A test beside the stand-in, with two keys configured, `aws2` (current) and `aws1`, and what the test changed put back."
  use ExUnit.CaseTemplate

  alias SamenKmsAws.StandIn

  @variables ~w(SAMEN_KMS_AWS_KEYS AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN)
  @id "AKIDSTANDIN"
  @secret "a-secret-of-the-stand-in"
  @arn2 "arn:aws:kms:eu-west-1:111122223333:key/22222222-12ab-34cd-56ef-1234567890ab"
  @arn1 "arn:aws:kms:us-east-1:111122223333:key/11111111-12ab-34cd-56ef-1234567890ab"

  def arn1, do: @arn1
  def arn2, do: @arn2
  def secret, do: @secret

  setup do
    before = for name <- @variables, do: {name, System.get_env(name)}

    on_exit(fn ->
      for {name, value} <- before, do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
      for key <- [:endpoint, :credentials], do: Application.delete_env(:samen_kms_aws, key)
    end)

    start_supervised!({StandIn, arns: [@arn1, @arn2], access_key_id: @id, secret: @secret})
    Application.put_env(:samen_kms_aws, :endpoint, StandIn.url())
    System.delete_env("AWS_SESSION_TOKEN")
    System.put_env(%{"SAMEN_KMS_AWS_KEYS" => "aws2:#{@arn2},aws1:#{@arn1}", "AWS_ACCESS_KEY_ID" => @id, "AWS_SECRET_ACCESS_KEY" => @secret})
    :ok
  end
end
