INSERT INTO `LNM_promo`
    (`id_filiere`, `id_statut`, `annee`, `site`, `nbGroupeTD`, `nbGroupeTP`)
VALUES
    (NULL, NULL, 2027, 'TEST CARTO', 1, 1);

SET @promo_test = LAST_INSERT_ID();

INSERT INTO `LNM_etudiant`
    (`nom`, `prenom`, `mail`, `password`, `password_updated`, `id_promo`, `id_origine`)
VALUES
    ('TEST_CARTO', 'Etudiant', 'test-carto@invalid.example',
     'NON_UTILISABLE_POUR_CONNEXION', 0, @promo_test, NULL);

SET @etudiant_test = LAST_INSERT_ID();

INSERT INTO `LNM_stage`
    (`entreprise`, `intitulé`, `description`, `adresse`, `ville`,
     `code_postal`, `pays`, `date_debut`, `date_fin`, `nature`,
     `id_etudiant`, `id_enseignant`, `latitude`, `longitude`)
VALUES
    ('TEST Carto Annecy A', 'Stage test cartographie A',
     'Donnée fictive pour tester le marqueur et le regroupement à Annecy.',
     NULL, 'Annecy', '74000', 'France', '2027-01-05', '2027-02-27',
     'Test cartographie', @etudiant_test, NULL, 45.8992, 6.1294),

    ('TEST Carto Annecy B', 'Stage test cartographie B',
     'Deuxième donnée fictive pour vérifier le regroupement à Annecy.',
     NULL, 'Annecy', '74000', 'France', '2027-02-02', '2027-03-27',
     'Test cartographie', @etudiant_test, NULL, 45.8992, 6.1294),

    ('TEST Carto Lyon', 'Stage test cartographie Lyon',
     'Donnée fictive située dans une autre ville française.',
     NULL, 'Lyon', '69000', 'France', '2027-01-12', '2027-03-06',
     'Test cartographie', @etudiant_test, NULL, 45.7640, 4.8357),

    ('TEST Carto Bruxelles', 'Stage test cartographie Bruxelles',
     'Donnée fictive située à l’étranger.',
     NULL, 'Bruxelles', '1000', 'Belgique', '2027-02-02', '2027-04-24',
     'Test cartographie', @etudiant_test, NULL, 50.8503, 4.3517),

    ('TEST Carto Bordeaux', 'Stage test cartographie sans coordonnées',
     'Donnée fictive volontairement dépourvue de coordonnées.',
     NULL, 'Bordeaux', '33000', 'France', '2027-03-02', '2027-04-24',
     'Test cartographie', @etudiant_test, NULL, NULL, NULL);