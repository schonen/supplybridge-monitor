"""base.py : petites fonctions communes d'accès aux données."""


def fetch_all(cur, sql, params=None):
    """Exécute une requête paramétrée et retourne toutes les lignes (liste de dictionnaires)."""
    cur.execute(sql, params or {})
    return cur.fetchall()


def fetch_one(cur, sql, params=None):
    """Exécute une requête paramétrée et retourne la première ligne (ou None)."""
    cur.execute(sql, params or {})
    return cur.fetchone()


def where_clause(conditions):
    """Assemble des conditions DÉJÀ paramétrées : ["mode = %(mode)s", ...] -> "WHERE ... AND ..."."""
    return ("WHERE " + " AND ".join(conditions)) if conditions else ""


def filters_from(**criteria):
    """
    Transforme des critères facultatifs en (conditions, paramètres).
    Exemple : filters_from(mode="Test", flow=None) -> (["mode = %(mode)s"], {"mode": "Test"})
    Les critères None sont ignorés. Les noms de colonnes viennent TOUJOURS du code, jamais du client.
    """
    conditions, params = [], {}
    for column, value in criteria.items():
        if value is not None:
            conditions.append(f"{column} = %({column})s")
            params[column] = value
    return conditions, params
