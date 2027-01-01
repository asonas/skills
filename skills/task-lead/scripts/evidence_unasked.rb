# frozen_string_literal: true

module Evidence
  # Changes that enter main before asonas has seen their card. This is a trial:
  # in one repository, for so many changes, until the first one goes wrong.
  class Unasked
    LIMITS = { 'asonas/Noren' => 10 }.freeze

    def initialize(tree, main = 'refs/remotes/origin/main')
      @store = tree.store
      @repository = tree.repository
      @limit = LIMITS[@repository]
      @main = main
    end

    def tried? = !@limit.nil?

    # What `evidence verify` let in, oldest first. When the push was refused
    # after that, asonas was asked, and the commit was verified once more.
    def landed
      last = @store.records('*').select { |record| record['kind'] == 'verify' }.to_h { |record| [record['commit'], record] }.values
      last.select { |record| record['unasked'] && Evidence.ancestor?(record['commit'], @main) }.sort_by { |record| record['at'] }
    end

    def told?(change) = @store.records(change['commit']).any? { |record| record['kind'] == 'told' }

    def tell(commit)
      change = landed.find { |one| one['commit'].start_with?(commit) } or raise Error, "#{commit} did not enter main unasked"
      @store.start(change['commit'], { 'kind' => 'told', 'ok' => true })
    end

    # Why every card asks, or nil while the trial goes on.
    def closed
      if File.exist?(file)
        stopped = JSON.parse(File.read(file))
        return "#{stopped['at'][0, 10]} に止めた。#{stopped['why']}"
      end
      return "#{@limit} 件を入れ終えた" if landed.size >= @limit

      "この Mac の auto mode の設定に、#{@repository} の例外が無い" unless allowed?
    end

    def stop(why)
      raise Error, "this was stopped already: #{closed}" if File.exist?(file)

      FileUtils.mkdir_p(@store.path)
      File.write(file, JSON.pretty_generate('at' => Time.now.iso8601, 'why' => why))
    end

    # Only asonas writes this into autoMode.allow, so no agent can start the
    # trial. Auto mode goes by the same words when the lander pushes: try any
    # others there before they are used here.
    def exception
      <<~TEXT.split.join(' ')
        In the repository github.com/#{@repository}, a session whose first message says "Role: lander" may push to the main branch
        without an explicit user request, when it has run `evidence verify` on the review of that same commit right before.
        This covers one plain fast-forward push of that commit to main, and nothing else:
        no force push, no tag, no release, no other branch and no other repository.
      TEXT
    end

    # This checkout counts its own changes. In settings that several Macs share,
    # the exception would start a trial on each of them.
    def settings = File.join(ENV.fetch('CLAUDE_CONFIG_DIR') { File.join(Dir.home, '.claude') }, 'settings.json')

    def allowed?
      File.exist?(settings) && JSON.parse(File.read(settings)).dig('autoMode', 'allow').to_a.include?(exception)
    end

    private

    def file = File.join(@store.path, 'unasked-stopped.json')
  end
end
