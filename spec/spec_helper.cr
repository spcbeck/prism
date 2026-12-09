require "spec"
require "file_utils"
require "../src/prism"
require "../src/prism/cli"

def with_temp_dir(& : String ->) : Nil
  dir = File.tempname("prism_spec")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end
