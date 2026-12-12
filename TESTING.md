## Installation

Install all needed gems to run the tests:

    appraisal install

The gems are installed into the global gem list.
The Gemfiles in the `gemfiles` folder are also re-generated.

## Run Tests

Run rubocop, then the tests against every released Rails version (each appraisal except `rails_edge`):

    rake

Or for one Rails version:

    appraisal rails_8.0 rake

Or against Rails edge (rails/rails `main`):

    appraisal rails_edge rake test

Or for one particular test file:

    appraisal rails_8.0 ruby test/controllers/articles_controller_test.rb

Or down to one test case:

    appraisal rails_8.0 ruby test/controllers/articles_controller_test.rb -n "/shows new article/"
