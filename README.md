# Leftovers

See what you can craft from the items gathering dust on your characters.

An [Ashita v4](https://ashitaxi.com) addon for Final Fantasy XI. It reads your
bags and lists the recipes they can make. That's all it does: it never sends
anything to the server, and never uses, moves, buys or sells an item.

## Install

Use **Code > Download ZIP**, then put the folder in your `addons` folder and rename
it to `leftovers`. In game:

    /addon load leftovers

`/leftovers` (or `/lo`) shows and hides the window.

## Use

Press **Refresh**. Your bags are read once and the recipe list is checked a small
batch per frame, so the game doesn't hitch. Nothing runs until you press it, and
the window tells you when your bags have changed since.

- **Ready now** - everything is in your main bag.
- **Move items** - you have it all, but some is in your safe, storage, locker,
  satchel, sack or case.
- **On another character** - needs items from a character you've ticked.

Open a recipe to see its skills and where each ingredient is. Sort by **slots
freed** (item slots you'd get back by making them all, assuming normal quality)
or **how many** you can make.

- Recipes 14 or more levels above your skill, or missing a key item, are hidden
  unless you untick the filter.
- Key items are only announced when you zone, so **zone once** on each character
  the first time. After that they are remembered.
- Each count stands alone: two recipes that share an ingredient can't both be
  made in full.
- Wardrobes and items up for sale in your bazaar are not counted.

## Other characters

The game only loads the logged-in character's items, so each character saves a
snapshot on refresh, zoning, logout and unload. Log in to each one once with
Leftovers loaded and it appears in the list, with the age of its snapshot. They
must all play from the same game folder.

Items that can't be delivered are shown but not counted. Some items can only be
sent within one account, so tick **different account** where that applies.

Snapshots are plain text in `config/addons/leftovers/`. Delete a
`bags_<Name>.txt` to forget that character. Key items are saved there too.

## License

GNU General Public License v3.0, see [LICENSE](LICENSE).

The recipe list is third-party data; its source is noted at the top of
`data/recipesBySkill.lua`. Private servers change recipes, so some may differ on
yours.
