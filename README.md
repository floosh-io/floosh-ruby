# floosh (Ruby)

The Floosh API client: Meta and TikTok ads through one key, every write through Floosh's write guard (paused by default, spend cap, approvals, dry run, undo). Standard library only; Ruby 3.0 or later.

```ruby
gem "floosh", git: "https://github.com/floosh-io/floosh-ruby"
```

```ruby
require "floosh"

floosh = Floosh::Client.new # reads FLOOSH_KEY
accounts = floosh.ad_accounts.list["data"]
camp = floosh.meta.campaigns.create("act_1234567890", name: "Spring sale", objective: "OUTCOME_TRAFFIC")
```

Docs: https://floosh.io/docs/sdks. Every resource call with a working example: https://floosh.io/docs/api-examples.
