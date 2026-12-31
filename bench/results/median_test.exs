ExUnit.start()

defmodule MedianTest do
  use ExUnit.Case
  @moduletag :tmp_dir

  test "rejects an empty results directory", %{tmp_dir: dir} do
    assert_raise ArgumentError, ~r/round/, fn -> Bench.Results.render(dir) end
  end

  test "requires every cell exactly once in each round", %{tmp_dir: dir} do
    rows =
      for {group, _, jobs, inputs} <- Bench.groups(%Bench.Inputs{}),
          job <- jobs,
          input <- Map.keys(inputs),
          do: "#{group}\t#{job}\t#{input}\t"

    write = fn round, keys, ns ->
      File.write!(Path.join(dir, "round-#{round}.tsv"), [
        Bench.Results.header(),
        "\n",
        Enum.map(keys, &"#{&1}#{ns}\n")
      ])
    end

    write.(1, rows, 3000)
    write.(2, rows, 1000)
    write.(3, rows, 2123.4)
    assert IO.iodata_to_binary(Bench.Results.render(dir)) =~ "| 2.123 | 2.123 | 1.000 |"
    write.(3, tl(rows), 2000)
    assert_raise ArgumentError, ~r/missing/, fn -> Bench.Results.render(dir) end
    write.(3, [hd(rows) | rows], 2000)
    assert_raise ArgumentError, ~r/duplicate/, fn -> Bench.Results.render(dir) end
  end
end
