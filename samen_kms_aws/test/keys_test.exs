defmodule SamenKmsAws.KeysTest do
  @moduledoc "Which keys of Amazon's the app may use, read from the environment."
  use ExUnit.Case, async: true

  alias SamenKmsAws.Keys

  @id "1234abcd-12ab-34cd-56ef-1234567890ab"

  test "names, regions and addresses are read, the current key first" do
    assert {:ok, [%{version: "aws2", region: "eu-west-1", host: "kms.eu-west-1.amazonaws.com"}, %{version: "aws1", region: "cn-north-1", host: "kms.cn-north-1.amazonaws.com.cn"}]} =
             Keys.parse(" aws2:arn:aws:kms:eu-west-1:111122223333:key/#{@id}, aws1:arn:aws-cn:kms:cn-north-1:111122223333:key/mrk-#{String.replace(@id, "-", "")}")

    assert {:ok, [%{host: "kms.us-gov-west-1.amazonaws.com"}]} = Keys.parse("aws1:arn:aws-us-gov:kms:us-gov-west-1:111122223333:key/#{@id}")
  end

  test "nothing set is not configured" do
    assert Keys.parse("") == {:error, :not_configured}
    assert Keys.parse("  ") == {:error, :not_configured}
  end

  test "an alias, a key id alone, a name of the other wrapper, another service and a stray host are refused" do
    good = "arn:aws:kms:eu-west-1:111122223333:key/#{@id}"
    assert {:ok, _} = Keys.parse("aws1:" <> good)

    for bad <- [
          "aws1:arn:aws:kms:eu-west-1:111122223333:alias/app",
          "aws1:" <> @id,
          "k1:" <> good,
          "aws1234567:" <> good,
          good,
          "aws1:arn:aws:s3:eu-west-1:111122223333:key/#{@id}",
          "aws1:arn:aws:kms:evil.example/:111122223333:key/#{@id}",
          "aws2:#{good},"
        ],
        do: assert(Keys.parse(bad) == {:error, :aws_keys_malformed}, bad)
  end

  test "two entries with one name or one key are refused" do
    [a, b] = for n <- [1, 2], do: "arn:aws:kms:eu-west-1:111122223333:key/#{n}#{@id}"
    assert {:ok, [_, _]} = Keys.parse("aws2:#{a},aws1:#{b}")
    assert Keys.parse("aws1:#{a},aws1:#{b}") == {:error, :aws_key_duplicate}
    assert Keys.parse("aws2:#{a},aws1:#{a}") == {:error, :aws_key_duplicate}
  end
end
