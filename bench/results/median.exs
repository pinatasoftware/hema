[dir] = System.argv()
markdown = Bench.Results.render(dir)
File.write!(Path.join(__DIR__, "median.md"), markdown)
IO.write(markdown)
