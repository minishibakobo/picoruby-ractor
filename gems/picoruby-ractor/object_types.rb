# With MRB_NO_BOXING an mrb_value has the type of its object beside the pointer, and all of mruby goes by that: a String
# that was moved away stays a String, an empty one, to every reference that is left. Here mrb_type() asks the object
# instead, which src/share.c marks. Nothing of mruby is changed for it: the build gets copies of two headers, one line of
# them written anew, in a directory that every C file of the build looks into first.
#
# With another boxing the type is in the object as it is.
module RactorObjectTypes
  LINE = /^#define mrb_type\(o\) +\(o\)\.tt$/
  INSTEAD = <<~C.chomp
    /* picoruby-ractor: the object says what it is; the reference may be older than its move to another Ractor */
    static inline enum mrb_vtype
    ractor_type_of(mrb_value o)
    {
      return o.tt > MRB_TT_CPTR ? ((struct RBasic*)o.value.p)->tt : o.tt;
    }
    #define mrb_type(o) ractor_type_of(o)
  C

  def self.apply(build, wanted)
    dir = "#{build.build_dir}/ractor_include"
    texts = wanted ? headers : {}
    now = Dir["#{dir}/mruby/*.h"].to_h { |file| [File.basename(file), File.read(file)] }
    if texts != now
      # what was compiled the other way does not fit, and rake would not see it
      FileUtils.rm_f(Dir["#{build.build_dir}/**/*.o"])
      FileUtils.rm_rf(dir)
      FileUtils.mkdir_p("#{dir}/mruby") if wanted
      texts.each { |name, text| File.write("#{dir}/mruby/#{name}", text) }
    end
    return unless wanted

    # a gem that is set up later takes over what the build has
    [build, *build.gems].flat_map { |b| b.compilers.compact }.each do |c|
      c.include_paths.unshift(dir) unless c.include_paths.include?(dir)
    end
  end

  def self.headers(from = "#{MRUBY_ROOT}/mrbgems/picoruby-mruby/lib/mruby/include/mruby")
    value, boxing = %w[value.h boxing_no.h].map { |name| File.read("#{from}/#{name}") }
    unless value.scan('#include "boxing_no.h"').size == 1 && boxing.scan(LINE).size == 1
      raise "picoruby-ractor: #{from}/boxing_no.h is not as this gem knows it, so that it can not have moved objects " \
            'checked. g.ractor moved: :fast (or RACTOR_MOVED=fast) builds without'
    end
    # away from their neighbours they have to name the directory
    { 'value.h' => value, 'boxing_no.h' => boxing.sub(LINE) { INSTEAD } }.transform_values do |text|
      text.gsub(%r{^(#\s*include) "([\w/]+\.h)"}, '\1 <mruby/\2>')
    end
  end
end
