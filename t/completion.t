use Mojo::Base -strict, -signatures;

use Test::More;

use Mojolicious::Lite;
use Test::Mojo;
use MCP::Client;
use MCP::Constants qw(INVALID_PARAMS);
use MCP::Server;
use Mojo::JSON qw(false true);
use Mojo::Promise;

my $server = MCP::Server->new;
$server->prompt(
  name        => 'review',
  arguments   => [{name => 'language'}, {name => 'framework'}],
  completions => {
    language  => sub ($prompt, $value, $args) { [grep {/^\Q$value/i} qw(JavaScript Perl Python)] },
    framework => sub ($prompt, $value, $args) {
      return Mojo::Promise->resolve(($args->{language} // '') eq 'Perl' ? ['Mojolicious'] : []);
    },
    many   => sub ($prompt, $value, $args) { [1 .. 101] },
    broken => sub ($prompt, $value, $args) { die 'Not working' },
    client => sub ($prompt, $value, $args) { [$prompt->context->client_info->{name}] }
  }
);
$server->prompt(name => 'secret', scopes => ['mcp:secret'], completions => {foo => sub { ['bar'] }});
$server->resource_template(
  uri_template => 'user://{name}',
  completions  => {
    name => sub ($template, $value, $args) { [grep {/^\Q$value/} qw(sebastian sri)] }
  }
);

any '/mcp' => $server->to_action({auth => sub ($c) { {scopes => []} }});

app->log->level('fatal');

my $t      = Test::Mojo->new;
my $client = MCP::Client->new(ua => $t->ua, url => $t->ua->server->url->path('/mcp'));
my $review = {type => 'ref/prompt', name => 'review'};

subtest 'Capabilities' => sub {
  is_deeply $client->discover->{capabilities}{completions}, {}, 'completions advertised';

  my $plain = MCP::Server->new;
  $plain->prompt;
  my $response = $plain->handle($client->build_request('server/discover'), MCP::Server::Context->new);
  is $response->{result}{capabilities}{completions}, undef, 'completions not advertised';
};

subtest 'Prompt' => sub {
  my $result = $client->complete($review, 'language', 'p');
  is_deeply $result->{completion}, {hasMore => false, total => 2, values => ['Perl', 'Python']}, 'right suggestions';
  is $result->{resultType}, 'complete', 'result type';
  is $result->{cacheScope}, undef,      'no cache scope';

  is_deeply $client->complete($review, 'client', '')->{completion}{values}, ['PerlClient'], 'context is available';
};

subtest 'Prompt (async, with other arguments)' => sub {
  my $result = $client->complete($review, 'framework', '', {language => 'Perl'});
  is_deeply $result->{completion}{values},                                     ['Mojolicious'], 'right suggestions';
  is_deeply $client->complete($review, 'framework', '')->{completion}{values}, [],              'no suggestions';
};

subtest 'Resource template' => sub {
  my $result = $client->complete({type => 'ref/resource', uri => 'user://{name}'}, 'name', 's');
  is_deeply $result->{completion}{values}, ['sebastian', 'sri'], 'right suggestions';
};

subtest 'Limit' => sub {
  my $completion = $client->complete($review, 'many', '')->{completion};
  is_deeply $completion->{values}, [map {"$_"} 1 .. 100], 'first 100 suggestions as strings';
  is $completion->{total},   101,  'total';
  is $completion->{hasMore}, true, 'has more';
};

subtest 'Unknown argument' => sub {
  is_deeply $client->complete($review, 'whatever', '')->{completion}, {hasMore => false, total => 0, values => []},
    'no suggestions';
};

subtest 'Errors' => sub {
  my $error = sub ($params) {
    return $client->send_request($client->build_request('completion/complete', $params))->{error};
  };
  my $argument = {name => 'language', value => ''};

  is $error->({})->{code}, INVALID_PARAMS, 'nothing';
  is $error->({ref => 'review', argument => $argument})->{code}, INVALID_PARAMS, 'invalid ref';
  is $error->({ref => {type => 'ref/tool'}, argument => $argument})->{code}, INVALID_PARAMS, 'unknown type';
  is $error->({ref => {%$review, name => 'nope'}, argument => $argument})->{code}, INVALID_PARAMS, 'unknown prompt';
  is $error->({ref => $review, argument => {name => 'language'}})->{code},              INVALID_PARAMS, 'no value';
  is $error->({ref => $review, argument => {name => 'language', value => []}})->{code}, INVALID_PARAMS, 'invalid value';

  eval { $client->complete({type => 'ref/prompt', name => 'secret'}, 'foo', '') };
  like $@, qr/Error -32003: Insufficient scope/, 'insufficient scope';
  eval { $client->complete($review, 'broken', '') };
  like $@, qr/Error -32603: Internal error/, 'exception';
};

done_testing;
