import Config

# catalog reads this at compile time. Its own config/ says "GBP", but Mix
# never loads a dependency's config: this one applies.
config :catalog, currency: "EUR"
