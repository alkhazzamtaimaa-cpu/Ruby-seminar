
#!/usr/bin/env ruby

require 'optparse'
require 'find'

VERSION = '1.0.0'
$SEARCHER_ERROR = false

Options = Struct.new(
  :after, :before, :color, :hidden, :ignore_case, :no_heading,
  keyword_init: true
)

HELP = <<~HELP
  usage: searcher [OPTIONS] PATTERN [PATH ...]
   -A, --after-context N    prints N following lines for each match
   -B, --before-context N   prints N preceding lines for each match
   -c, --color              highlight the matched phrase in the output
   -C, --context N          print N preceding and following lines
   -h, --hidden             search hidden files and folders
       --help               print this message
   -i, --ignore-case        search case-insensitively
       --no-heading         print filename with every result line

  PATTERN is a Ruby regular expression. PATH may be a file or directory.
  If PATH is omitted, the current directory is searched.
HELP

# --------------------------------------------------
# 1. Parse command-line arguments
# --------------------------------------------------

def parse_arguments(argv)

  options = Options.new(
    after: 0,
    before: 0,
    color: false,
    hidden: false,
    ignore_case: false,
    no_heading: false
  )

  parser = OptionParser.new

  parser.on('-A N', '--after-context N', Integer) do |n|
    options.after = n
  end

  parser.on('-B N', '--before-context N', Integer) do |n|
    options.before = n
  end

  parser.on('-c', '--color') do
    options.color = true
  end

  parser.on('-C N', '--context N', Integer) do |n|
    options.before = n
    options.after = n
  end

  parser.on('-h', '--hidden') do
    options.hidden = true
  end

  parser.on('--help') do
    puts HELP
    exit 0
  end

  parser.on('-i', '--ignore-case') do
    options.ignore_case = true
  end

  parser.on('--no-heading') do
    options.no_heading = true
  end

  begin
    parser.parse!(argv)
  rescue OptionParser::ParseError => e
    warn "searcher: #{e.message}"
    warn 'Try --help for usage.'
    exit 2
  end

  if options.after.negative? || options.before.negative?
    warn 'searcher: context values must be non-negative integers'
    exit 2
  end

  if argv.empty?
    warn 'searcher: missing PATTERN'
    warn 'Try --help for usage.'
    exit 2
  end

  pattern = argv.shift
  paths = argv.empty? ? ['.'] : argv

  [options, pattern, paths]
end

# --------------------------------------------------
# 2. Check whether a file is searchable text
# --------------------------------------------------

def searchable_text_file?(path)

  File.open(path, 'rb') do |file|
    sample = file.read(8192) || ''.b
    return false if sample.include?("\0".b)
  end

  File.open(path, 'rb') do |file|
    file.each_line do |line|
      unless line.dup.force_encoding(Encoding::UTF_8).valid_encoding?
        return false
      end
    end
  end

  true

rescue SystemCallError, IOError => e
  warn "searcher: #{path}: #{e.message}"
  $SEARCHER_ERROR = true
  false
end

# --------------------------------------------------
# 3. Recursively find candidate files
# --------------------------------------------------

def each_candidate_file(paths, include_hidden)

  paths.each do |path|

    unless File.exist?(path) || File.symlink?(path)
      warn "searcher: #{path}: No such file or directory"
      $SEARCHER_ERROR = true
      next
    end

    if File.file?(path)

      yield path

    elsif File.directory?(path)

      Find.find(path) do |entry|

        relative = entry.sub(
          %r{\A#{Regexp.escape(path)}/?}, ''
        )

        hidden_component = relative
          .split(File::SEPARATOR)
          .any? { |part| part.start_with?('.') }

        if !include_hidden && hidden_component

          if File.directory?(entry)
            Find.prune
          else
            next
          end

        end

        yield entry if File.file?(entry)

      end

    else
      next
    end

  rescue SystemCallError => e
    warn "searcher: #{path}: #{e.message}"
    $SEARCHER_ERROR = true
  end

end

# --------------------------------------------------
# 4. Format output and highlight matches
# --------------------------------------------------

def format_line(path, number, text, matched, regex, options)

  content = text.end_with?("\n") ? text[0...-1] : text
  content = content[0...-1] if content.end_with?("\r")

  if options.color && matched
    content = content.gsub(regex) do |hit|
      "\e[1;31m#{hit}\e[0m"
    end
  end

  prefix = options.no_heading ? "#{path}:" : ''
  separator = matched ? ':' : '-'

  "#{prefix}#{number}#{separator}#{content}"

end

# --------------------------------------------------
# 5. Search inside an individual file
# --------------------------------------------------

def search_file(path, regex, options, output_state)

  return unless searchable_text_file?(path)

  before_buffer = []
  after_remaining = 0
  block = []
  last_printed_number = 0
  file_had_output = false

  flush_block = lambda do

    unless block.empty?

      puts '--' if output_state[:printed_block]

      unless options.no_heading
        puts path unless file_had_output
      end

      block.each do |item|
        puts format_line(
          path,
          item[:number],
          item[:text],
          item[:matched],
          regex,
          options
        )
      end

      output_state[:printed_block] = true
      file_had_output = true
      block.clear

    end

  end

  add_to_block = lambda do |number, text, matched|

    return if number <= last_printed_number

    if !block.empty? && number > block.last[:number] + 1
      flush_block.call
    end

    block << {
      number: number,
      text: text,
      matched: matched
    }

    last_printed_number = number

  end

  File.open(path, 'rb') do |file|

    file.each_line.with_index(1) do |raw_line, line_number|

      line = raw_line.dup.force_encoding(Encoding::UTF_8)
      is_match = regex.match?(line)

      if is_match

        before_buffer.each do |entry|
          add_to_block.call(
            entry[:number],
            entry[:text],
            false
          )
        end

        add_to_block.call(line_number, line, true)

        after_remaining = options.after

      elsif after_remaining.positive?

        add_to_block.call(line_number, line, false)
        after_remaining -= 1

      end

      before_buffer << {
        number: line_number,
        text: line
      }

      before_buffer.shift while before_buffer.length > options.before

    end

  end

  flush_block.call

rescue SystemCallError, IOError => e
  warn "searcher: #{path}: #{e.message}"
  $SEARCHER_ERROR = true
end

# --------------------------------------------------
# 6. Main program
# --------------------------------------------------

options, pattern, paths = parse_arguments(ARGV.dup)

pattern = pattern.dup.force_encoding(Encoding::UTF_8)

unless pattern.valid_encoding?
  warn 'searcher: PATTERN is not valid UTF-8'
  exit 2
end

begin

  regex_options = options.ignore_case ? Regexp::IGNORECASE : 0
  regex = Regexp.new(pattern, regex_options)

rescue RegexpError => e
  warn "searcher: invalid regular expression: #{e.message}"
  exit 2
end

# --------------------------------------------------
# 7. Process all files
# --------------------------------------------------

output_state = {
  printed_block: false
}

seen = {}

each_candidate_file(paths, options.hidden) do |file|

  expanded = File.expand_path(file)

  next if seen[expanded]

  seen[expanded] = true

  search_file(
    file,
    regex,
    options,
    output_state
  )

end

# --------------------------------------------------
# 8. Exit status
# --------------------------------------------------

exit(2) if $SEARCHER_ERROR

exit(output_state[:printed_block] ? 0 : 1)

