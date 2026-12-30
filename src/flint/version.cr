module Flint
  VERSION = {{ read_file("#{__DIR__}/../../shard.yml").split("\nversion: ")[1].split("\n")[0] }}
end
