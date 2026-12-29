#
# This example implements everything the official MCP conformance test suite expects from a server
#
# $ perl examples/conformance_http.pl daemon
# $ npx @modelcontextprotocol/conformance server --url http://127.0.0.1:3000/mcp --requirements 2026-07-28
#
# The names and results of all tools, prompts, and resources are given by the test suite. One of the required scenarios
# ("server-stateless") is expected to fail, because MCP::Server::Legacy still answers "initialize" requests. The Tasks
# extension is not supported yet.
#
use Mojolicious::Lite -signatures;

use MCP::Server;
use Mojo::File qw(curfile);
use Mojo::JSON qw(false to_json true);
use Mojo::Promise;
use Mojo::Util qw(b64_encode);

my $apps  = curfile->dirname->sibling('t', 'apps');
my $image = $apps->child('mojolicious.png')->slurp;
my $audio = $apps->child('empty.wav')->slurp;

my $server = MCP::Server->new(name => 'conformance', cache_ttl => 300_000);

sub form ($message, %props) {
  return {
    method => 'elicitation/create',
    params => {
      mode            => 'form',
      message         => $message,
      requestedSchema => {type => 'object', properties => \%props, required => [sort keys %props]}
    }
  };
}

sub sampling ($text) {
  return {
    method => 'sampling/createMessage',
    params => {messages => [{role => 'user', content => {type => 'text', text => $text}}], maxTokens => 100}
  };
}
sub roots () { return {method => 'roots/list', params => {}} }

# Only accept answers of the kind that was asked for
sub answer ($p, $name, $key) {
  my $res = ($p->context->input_responses // {})->{$name};
  return undef unless ref $res eq 'HASH' && ($res->{action} // '') eq 'accept' && ref $res->{content} eq 'HASH';
  return $res->{content}{$key};
}
sub responses ($p) { $p->context->input_responses // {} }

my $tool = sub ($name, $description, $code, %extra) {
  $server->tool(name => $name, description => $description, code => $code, %extra);
};

$tool->('test_simple_text',   'Simple text', sub ($t, $a) {'This is a simple text response for testing.'});
$tool->('test_image_content', 'Image',       sub ($t, $a) { $t->image_result($image) });
$tool->('test_audio_content', 'Audio',       sub ($t, $a) { $t->audio_result($audio) });
$tool->(
  'test_embedded_resource',
  'Embedded resource',
  sub ($t, $a) {
    return {
      content => [{
        type     => 'resource',
        resource => {
          uri      => 'test://embedded-resource',
          mimeType => 'text/plain',
          text     => 'This is an embedded resource content.'
        }
      }]
    };
  }
);
$tool->(
  'test_multiple_content_types',
  'Mixed content',
  sub ($t, $a) {
    my $res = $t->image_result($image);
    unshift @{$res->{content}}, {type => 'text', text => 'Multiple content types test:'};
    push @{$res->{content}},
      {
      type     => 'resource',
      resource => {
        uri      => 'test://mixed-content-resource',
        mimeType => 'application/json',
        text     => to_json({test => 'data', value => 123})
      }
      };
    return $res;
  }
);
$tool->(
  'test_error_handling', 'Error',
  sub ($t, $a) { $t->text_result('This tool intentionally returns an error for testing', 1) }
);
$tool->(
  'test_tool_with_progress',
  'Progress',
  sub ($t, $a) {
    my $c = $t->context;
    return Mojo::Promise->resolve->then(sub { $c->notify_progress(0, 100, 'Step 0'); Mojo::Promise->timer(0.05) })
      ->then(sub { $c->notify_progress(50,  100, 'Step 50');  Mojo::Promise->timer(0.05) })
      ->then(sub { $c->notify_progress(100, 100, 'Step 100'); 'done' });
  }
);
$tool->(
  'test_tool_with_logging', 'Logging',
  sub ($t, $a) { $t->context->notify_log(info => $_) for 'started', 'processing', 'completed'; 'done' }
);
$tool->(
  'test_logging_tool', 'Logging', sub ($t, $a) { $t->context->notify_log(info => 'Diagnostic'); 'Logging evaluated' }
);
$tool->(
  'test_streaming_elicitation',
  'Streaming',
  sub ($t, $a) {
    $t->context->notify_progress(50, 100);
    return 'Streaming complete' if defined answer($t, 'q', 'ok');
    return $t->input_required({q => form('OK?', ok => {type => 'boolean'})});
  }
);
$tool->('test_trigger_tool_change',   'Trigger', sub ($t, $a) { $server->notify_list_changed('tools');   'Triggered' });
$tool->('test_trigger_prompt_change', 'Trigger', sub ($t, $a) { $server->notify_list_changed('prompts'); 'Triggered' });

# Needs sampling, our server is responsible for rejecting clients without it
$tool->(
  'test_missing_capability',
  'Needs sampling',
  sub ($t, $a) { responses($t)->{s} ? 'Success' : $t->input_required({s => sampling('Hi')}) }
);

$tool->(
  'test_input_required_result_elicitation',
  'MRTR elicitation',
  sub ($t, $a) {
    my $name = answer($t, 'user_name', 'name');
    return
      defined $name
      ? "Hello, $name!"
      : $t->input_required({user_name => form('What is your name?', name => {type => 'string'})});
  }
);
$tool->(
  'test_input_required_result_sampling',
  'MRTR sampling',
  sub ($t, $a) {
    my $res = responses($t)->{sample_request};
    return "Sampling result: $res->{content}{text}" if $res && ref $res->{content} eq 'HASH';
    return $t->input_required({sample_request => sampling('What is the capital of France?')});
  }
);
$tool->(
  'test_input_required_result_list_roots',
  'MRTR roots',
  sub ($t, $a) {
    my $res = responses($t)->{roots_request};
    return 'Found ' . @{$res->{roots}} . ' root(s)' if $res && ref $res->{roots} eq 'ARRAY';
    return $t->input_required({roots_request => roots()});
  }
);
for my $name (qw(request_state tampered_state)) {
  my $text = $name eq 'request_state' ? 'state-ok: requestState validated' : 'integrity-ok: state verified';
  $tool->(
    "test_input_required_result_$name",
    'MRTR state',
    sub ($t, $a) {
      my $state = $t->context->request_state;
      return $text if $state && $state->{kind} eq $name && answer($t, 'confirm', 'ok');
      return $t->input_required({confirm => form('Please confirm', ok => {type => 'boolean'})}, {kind => $name});
    }
  );
}
$tool->(
  'test_input_required_result_multiple_inputs',
  'MRTR multiple',
  sub ($t, $a) {
    my ($r, $state) = (responses($t), $t->context->request_state);
    my $name = answer($t, 'user_name', 'name');
    return "Name: $name; Greeting: $r->{greeting}{content}{text}; Roots: " . @{$r->{client_roots}{roots}}
      if $state && defined $name && $r->{greeting} && $r->{client_roots};
    return $t->input_required(
      {
        user_name    => form('What is your name?', name => {type => 'string'}),
        greeting     => sampling('Generate a greeting'),
        client_roots => roots()
      },
      {kind => 'multiple'}
    );
  }
);
$tool->(
  'test_input_required_result_multi_round',
  'MRTR rounds',
  sub ($t, $a) {
    my $state = $t->context->request_state // {round => 0};
    if ($state->{round} == 1 && defined(my $name = answer($t, 'step1', 'name'))) {
      return $t->input_required({step2 => form('Step 2: Favorite color?', color => {type => 'string'})},
        {round => 2, name => $name});
    }
    if ($state->{round} == 2 && defined(my $color = answer($t, 'step2', 'color'))) {
      return "Multi-round complete for $state->{name} who likes $color";
    }
    return $t->input_required({step1 => form('Step 1: What is your name?', name => {type => 'string'})}, {round => 1});
  }
);
$tool->(
  'test_input_required_result_capabilities',
  'MRTR capabilities',
  sub ($t, $a) {
    return 'capabilities-ok: received ' . join(',', sort keys %{responses($t)}) if keys %{responses($t)};
    my $caps = $t->context->client_capabilities // {};
    my %req;
    $req{elicit_input} = form('Input', value => {type => 'string'}) if $caps->{elicitation};
    $req{sample_input} = sampling('Sample request')                 if $caps->{sampling};
    return keys %req ? $t->input_required(\%req, {kind => 'caps'}) : 'No supported capabilities declared';
  }
);
$tool->(
  'json_schema_2020_12_tool',
  'JSON Schema 2020-12',
  sub ($t, $a) { 'called with ' . to_json($a) },
  input_schema => {
    '$schema' => 'https://json-schema.org/draft/2020-12/schema',
    type      => 'object',
    '$defs'   => {
      address => {
        '$anchor'  => 'addressDef',
        type       => 'object',
        properties => {street => {type => 'string'}, city => {type => 'string'}}
      }
    },
    properties => {
      name          => {type   => 'string'},
      address       => {'$ref' => '#/$defs/address'},
      contactMethod => {type   => 'string', enum => ['phone', 'email']},
      phone         => {type   => 'string'},
      email         => {type   => 'string'}
    },
    allOf                => [{anyOf => [{required => ['phone']}, {required => ['email']}]}],
    if                   => {properties => {contactMethod => {const => 'phone'}}, required => ['contactMethod']},
    then                 => {required   => ['phone']},
    else                 => {required   => ['email']},
    additionalProperties => false
  }
);
$tool->(
  'test_custom_header',
  'Header',
  sub ($t, $a) {"Region: $a->{region}"},
  input_schema => {
    type       => 'object',
    properties => {region => {type => 'string', 'x-mcp-header' => 'Region'}},
    required   => ['region']
  }
);

$server->resource(
  uri         => 'test://static-text',
  name        => 'static-text',
  title       => 'Static Text Resource',
  description => 'A static text resource for testing',
  code        => sub ($r) {'This is the content of the static text resource.'}
);
$server->resource(
  uri         => 'test://static-binary',
  name        => 'static-binary',
  description => 'A static binary resource',
  mime_type   => 'image/png',
  code        => sub ($r) { $r->binary_resource($image) }
);
$server->resource_template(
  uri_template => 'test://template/{id}/data',
  name         => 'template',
  description  => 'A resource template with parameter substitution',
  mime_type    => 'application/json',
  code         => sub ($r, $a) { to_json({id => $a->{id}, templateTest => true, data => "Data for ID: $a->{id}"}) }
);

$server->prompt(
  name        => 'test_simple_prompt',
  title       => 'Simple Test Prompt',
  description => 'A simple prompt',
  code        => sub ($p, $a) {'This is a simple prompt for testing.'}
);
$server->prompt(
  name        => 'test_prompt_with_arguments',
  description => 'A prompt with required arguments',
  arguments   => [
    {name => 'arg1', description => 'First test argument',  required => true},
    {name => 'arg2', description => 'Second test argument', required => true}
  ],
  completions => {
    arg1 => sub ($p, $value, $a) { [grep {/^\Q$value/} qw(test testing paris)] }
  },
  code => sub ($p, $a) {"Prompt with arguments: arg1='$a->{arg1}', arg2='$a->{arg2}'"}
);
$server->prompt(
  name        => 'test_prompt_with_embedded_resource',
  description => 'A prompt that includes an embedded resource',
  arguments   => [{name => 'resourceUri', description => 'URI of the resource to embed', required => true}],
  code        => sub ($p, $a) {
    my $res = $p->text_prompt('Please process the embedded resource above.');
    unshift @{$res->{messages}},
      {
      role    => 'user',
      content => {
        type     => 'resource',
        resource =>
          {uri => $a->{resourceUri}, mimeType => 'text/plain', text => 'Embedded resource content for testing.'}
      }
      };
    return $res;
  }
);
$server->prompt(
  name        => 'test_prompt_with_image',
  description => 'A prompt that includes image content',
  code        => sub ($p, $a) {
    my $res = $p->text_prompt('Please analyze the image above.');
    unshift @{$res->{messages}},
      {role => 'user', content => {type => 'image', data => b64_encode($image, ''), mimeType => 'image/png'}};
    return $res;
  }
);
$server->prompt(
  name        => 'test_input_required_result_prompt',
  description => 'MRTR prompt',
  code        => sub ($p, $a) {
    my $context = answer($p, 'user_context', 'context');
    return "Prompt with context: $context" if defined $context;
    return $p->input_required(
      {user_context => form('What context should the prompt use?', context => {type => 'string'})});
  }
);

$server->skill(path => curfile->dirname->sibling('t', 'skills', 'code-review'));

any '/mcp' => $server->to_action({
  streaming => 1,
  origins   => sub ($c, $origin) { $origin =~ m!^https?://(?:localhost|127\.0\.0\.1|\[::1\])(?::\d+)?\z! }
});
app->start;
