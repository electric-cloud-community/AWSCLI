package FlowPlugin::AWSCLI;
use strict;
use warnings;
use base qw/FlowPDF/;
use FlowPDF::Log;
use Data::Dumper;
use JSON;

# Feel free to use new libraries here, e.g. use File::Temp;

# Service function that is being used to set some metadata for a plugin.
sub pluginInfo {
    return {
        pluginName          => '@PLUGIN_KEY@',
        pluginVersion       => '@PLUGIN_VERSION@',
        configFields        => [ 'config' ],
        configLocations     => [ 'ec_plugin_cfgs' ],
        defaultConfigValues => {}
    };
}

# Auto-generated method for the connection check.
# Add your code into this method and it will be called when configuration is getting created.
# $self - reference to the plugin object
# $p - step parameters
# $sr - StepResult object
# Parameter: config
# Parameter: desc
# Parameter: region
# Parameter: authType
# Parameter: roleArn
# Parameter: credential
# Parameter: sessionToken_credential
# Parameter: checkConnectionResource

sub checkConnection {
    my ($self, $p, $sr) = @_;

    eval {
        # Use $configValues to check connection, e.g. perform some ping request
        # my $client = Client->new($configValues); $client->ping();
        my $command = $self->wrapAuth();
        $command->addArguments("sts", "get-caller-identity");
        my $res = $self->_cli()->runCommand($command);
        if ($res->getCode() != 0) {
            die "Failed to execute sts get-caller-identity: code " . $res->getCode() . ", stderr: " . _redact($res->getStderr());
        }
        logInfo($res->getStdout());
        1;
    } or do {
        my $err = $@;
        # Use this property to surface the connection error details in the CD server UI
        $sr->setOutcomeProperty("/myJob/configError", $err);
        $sr->apply();
        die $err;
    };
}
## === check connection ends ===

sub _cli {
    my ($self) = @_;

    unless ($self->{cli}) {
        my $cli = FlowPDF::ComponentManager->loadComponent('FlowPDF::Component::CLI', {
            workingDirectory => $ENV{COMMANDER_WORKSPACE}
        });
        $self->{cli} = $cli;
    }
    return $self->{cli};
}

sub wrapAuth {
    my ($self) = @_;

    my $context = $self->getContext();

    my $configValues = $context->getConfigValues();

    my $awsCli = $configValues->getParameter('cliPath');

    $ENV{AWS_DEFAULT_OUTPUT} = 'json';

    my $authType = $configValues->getRequiredParameter('authType')->getValue();
    my $defRegion = $configValues->getRequiredParameter('region')->getValue();
    $ENV{AWS_DEFAULT_REGION} = $defRegion;

    unless($ENV{AWS_ACCESS_KEY_ID} && $ENV{AWS_SECRET_ACCESS_KEY}) {
        if ($authType eq 'sts' || $authType eq 'basic' || $authType eq 'sessionToken') {
            my $cred = $configValues->getRequiredParameter('credential');
            my $clientId = $cred->getUserName();
            my $secret = $cred->getSecretValue();

            $ENV{AWS_ACCESS_KEY_ID} = $clientId;
            $ENV{AWS_SECRET_ACCESS_KEY} = $secret;

            if ($authType eq 'sts') {
                logInfo("Role assumption...");
                my $roleArn = $configValues->getRequiredParameter('roleArn');
                my $assumeCli = $self->_cli()->newCommand($awsCli);
                my $jobId = $ENV{COMMANDER_JOBID};
                my $sessionName = $configValues->getParameter('sessionName');
                unless ($sessionName) {
                    $sessionName = "cd-awscli-plugin-session-$jobId";
                }
                else {
                    $sessionName = $sessionName->getValue();
                }
                $assumeCli->addArguments('sts', 'assume-role', '--role-arn', $roleArn, '--role-session-name', $sessionName);
                my $response = $self->_cli()->runCommand($assumeCli);
                if ($response->getCode() != 0) {
                    die "Failed to assume role $roleArn: " . $response->getStderr();
                }
                my $output = $response->getStdout();
                my $c = decode_json($output);
                $ENV{AWS_SESSION_TOKEN} = $c->{Credentials}->{SessionToken};
                $ENV{AWS_ACCESS_KEY_ID} = $c->{Credentials}->{AccessKeyId};
                $ENV{AWS_SECRET_ACCESS_KEY} = $c->{Credentials}->{SecretAccessKey};
            }
        }

        if ($authType eq 'sessionToken') {
            logInfo("Using session token...");
            my $cred = $configValues->getRequiredParameter('sessionToken_credential');
            my $secret = $cred->getSecretValue();

            $ENV{AWS_SESSION_TOKEN} = $secret;
        }
    }

    my $command = $self->_cli()->newCommand($awsCli);
    if ($configValues->getParameter('debugLevel')->getValue() + 0 > 1) {
        logDebug("Turning on debug on aws cli");
        $command->addArguments('--debug');
    }
    if ($configValues->isParameterExists('globalFlags')) {
        my $globalRaw = $configValues->getParameter('globalFlags')->getValue();
        my @flags = split(/\n+/, $globalRaw);
        $command->addArguments(@flags);
    }
    if ($configValues->isParameterExists('envConfig')) {
        my $envRaw = $configValues->getParameter('envConfig')->getValue();
        _setEnv($envRaw);
    }
    _maskAwsSecrets();
    return $command;
}

# AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN can be set at run time (STS assume-role, machine
# environment, the Environment Variables fields). Those values are not config credentials, so
# FlowPDF does not mask them unless told to. Other environment variable values are not masked.
sub _maskAwsSecrets {
    FlowPDF::Log->setMaskPatterns($_) for grep { $_ } @ENV{qw/AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN/};
}

# For stderr of aws --debug: masks registered secrets, and by key name the values that botocore
# prints and the plugin never sees: x-amz-security-token and x-amz-sso_bearer_token headers,
# response bodies of assume-role, AssumeRoleWithWebIdentity (IRSA) and SSO GetRoleCredentials,
# WebIdentityToken, and the SSO OIDC CreateToken body (clientSecret, refreshToken)
sub _redact {
    my ($text) = @_;
    # plain function call on purpose: FlowPDF::Log->maskLine(...) returns the string "FlowPDF::Log"
    $text = FlowPDF::Log::maskLine($text // q{});
    $text =~ s/((?:x-amz-security-token|secret_?access_?key|session_?token|web_?identity_?token|sso_?bearer_?token|access_?token|refresh_?token|client_?secret)(?:['"]?\s*[:=]\s*b?['"]?|>))[^'"\s,}<&]+/$1\[PROTECTED]/gi;
    return $text;
}


sub _setEnv {
    my ($raw) = @_;

    for my $pair (split(/\n/, $raw)) {
        chomp $pair;
        unless($pair) {
            next;
        }
        my ($key, $value) = split(/=/, $pair, 2);
        $ENV{$key} = $value;
        logInfo("Using environment variable $key");
    }
    _maskAwsSecrets();
}


sub _parseArguments {
    my ($arguments) = @_;

    my @args = ();
    my $isEscaping = 0;
    my $inQuotes = 0;
    my $running = "";
    for my $c (split(//, $arguments)) {
        if ($c eq '\\') {
            $isEscaping = 1;
        }
        elsif ($c =~ /'|"/ && !$isEscaping) {
            $inQuotes = !$inQuotes;
        }

        $isEscaping = 0;

        if ($c =~ /\s/ && !$inQuotes) {

            push @args, $running;
            $running = '';
        }
        else {
            $running .= $c;
        }
    }

    if ($running) {
        push @args, $running;
    }

    @args = grep { $_ } @args;
    @args = map { s/^['"]?//; s/['"]?$//; $_ } @args;
    return @args;
}


# Auto-generated method for the procedure Run CLI/Run CLI
# Add your code into this method and it will be called when step runs
# $self - reference to the plugin object
# $p - step parameters
# Parameter: config
# Parameter: command

# $sr - StepResult object
sub runCLI {
    my ($self, $p, $sr) = @_;

    my $cli = $self->_cli();

    my $command = $self->wrapAuth();

    my $service = $p->{serviceName};
    $command->addArguments($service);

    my $argsRaw = $p->{arguments};
    logDebug("Got arguments: $argsRaw");
    my @arguments = _parseArguments($argsRaw);
    logDebug("Split arguments: ", \@arguments);
    for my $arg (@arguments) {
        chomp $arg;
        unless($arg) {
            next;
        }
        if ($arg =~ /^--/) {
            my ($key, $value) = split(/\s/, $arg, 2);
            $command->addArguments($key);
            if ($value) {
                $command->addArguments($value);
            }
        }
        else {
            $command->addArguments($arg);
        }
    }
    if ($p->{env}) {
        _setEnv($p->{env});
    }
    logDebug("Command: ", $command);
    my $res = $cli->runCommand($command);
    # with Output File the output must not reach the log; --debug stderr is redacted
    logDebug("Response:", { %$res, stdout => ($p->{outputFile} ? '[not logged, Output File is set]' : $res->getStdout()),
        stderr => _redact($res->getStderr()) });
    if ($res->getCode() != 0) {
        die "Failed to execute command: code " . $res->getCode() . ", error: " . _redact($res->getStderr());
    }
    my $stdout = $res->getStdout();

    my $outputFile = $p->{outputFile};
    if ($outputFile) {
        logInfo("Got response");
        # Probably there is something secret in that stdout so let's play it cool
        open my $fh, ">", $outputFile or die "Cannot open $outputFile for writing: $!";
        print $fh $stdout;
        close $fh;
        logInfo("Saved response to the file $outputFile");
        $sr->setOutputParameter('output', '');
        $sr->setJobStepSummary("Saved response to the file $outputFile");
    }
    else {
        logInfo("Response: $stdout");
        $sr->setOutputParameter('output', $stdout);
        my $summary = length($stdout) > 200 ? substr($stdout, 0, 200) . '[TRUNCATED]' : $stdout;
        $sr->setJobStepSummary("Response: $summary");
    }

}
# Auto-generated method for the procedure Run Script/Run Script
# Add your code into this method and it will be called when step runs
# $self - reference to the plugin object
# $p - step parameters
# Parameter: config
# Parameter: script

# $sr - StepResult object
sub runScript {
    my ($self, $p, $sr) = @_;

    my $script = $p->{script};
    # do NOT remove this variable
    my $cli = $self->_cli();

    my $response = eval "$script";
    # the script may use (or set) AWS credentials without calling wrapAuth
    _maskAwsSecrets();
    if ($@) {
        die "Failed to execute the script: $@";
    }
    if(ref $response) {
        $response = encode_json($response);
    }
    # through the logger, so that registered secrets are masked
    logInfo("Response: $response");
    $sr->setOutputParameter('response', $response);
    my $summary = length($response) > 200 ? substr($response, 0, 200) . '...' : $response;
    $sr->setJobStepSummary("Response: $summary");
}


## === step ends ===
# Please do not remove the marker above, it is used to place new procedures into this file.


1;
